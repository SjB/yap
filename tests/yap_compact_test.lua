-- yap-test: slow mock_slow
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local document = require("harness.model.document")
local structure = require("harness.model.structure")
local frontmatter = require("harness.model.frontmatter")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.mkdir(tmp .. "/skills", "p")
local function w(path, text)
  local f = io.open(path, "w")
  f:write(text)
  f:close()
end

yap.setup({
  bin = th.BIN,
  templates_dir = tmp .. "/templates",
  skills_dir = tmp .. "/skills",
})

-- ── compact_delete: deterministic, no mock ──────────────────────────────
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ui
  for i, l in ipairs(lines) do
    if l:match("^# @user%s*$") then
      ui = i
      break
    end
  end
  vim.api.nvim_buf_set_lines(buf, ui - 1, -1, false, {
    "# @user",
    "",
    "original question",
    "",
    "# @assistant",
    "",
    "original answer",
    "",
    "# @user",
    "",
    "Summarize everything.",
    "",
    "# @assistant",
    "",
    "The summary.",
    "",
    "# @user",
    "",
  })
  require("harness.session.maintain").delete(buf)
  local text = th.lines(buf)
  assert(text:match("^%-%-%-"), "frontmatter lost: " .. text)
  assert(text:match("# @system"), "system block lost: " .. text)
  -- System content may come from a user AGENTS.md or the default; require it to be non-empty,
  -- not a specific string.
  do
    local lines = vim.split(text, "\n", { plain = true })
    local sys, next_head
    for i, l in ipairs(lines) do
      if l:match("^# @system%s*$") then
        sys = i
        break
      end
    end
    if sys then
      for j = sys + 1, #lines do
        if lines[j]:match("^# @%a+%s*$") then
          next_head = j - 1
          break
        end
      end
      next_head = next_head or #lines
      local nonempty = false
      for k = sys + 1, next_head do
        if lines[k] and not lines[k]:match("^%s*$") then
          nonempty = true
          break
        end
      end
      assert(nonempty, "system content lost: " .. text)
    else
      assert(false, "system block lost: " .. text)
    end
  end
  assert(text:match("The summary%."), "summary lost: " .. text)
  assert(text:match("# @user"), "trailing user prompt lost: " .. text)
  assert(not text:match("original question"), "old history not deleted: " .. text)
  local roles = {}
  for _, m in ipairs(document.messages(buf)) do
    roles[#roles + 1] = m.role
  end
  assert(vim.deep_equal(roles, { "system", "assistant" }), "parse roles: " .. vim.inspect(roles))
end

-- ── cut marker: keep history, drop it from the request ──────────────────
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ui
  for i, l in ipairs(lines) do
    if l:match("^# @user%s*$") then
      ui = i
      break
    end
  end
  vim.api.nvim_buf_set_lines(buf, ui - 1, -1, false, {
    "# @user",
    "",
    "original question",
    "",
    "# @assistant",
    "",
    "original answer",
    "",
    "# @user",
    "",
    "Summarize everything.",
    "",
    "# @assistant",
    "",
    "The summary.",
    "",
    "# @user",
    "",
  })
  require("harness.session.maintain").cut(buf)
  local text = th.lines(buf)
  assert(text:match("original question"), "cut marker deleted the kept history: " .. text)
  assert(text:match("The summary%."), "summary lost: " .. text)
  local compact
  for _, r in ipairs(structure.parse(buf).regions) do
    if r.kind == "compact" then
      compact = r
    end
  end
  assert(compact, "no compact region after cut")
  local cut_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(cut_lines[compact.start - 1] == "", "no blank before compact fold")
  assert(cut_lines[compact.finish + 1] == "", "no blank after compact fold")
  assert(cut_lines[compact.start - 2] == "Summarize everything.", "extra blank before compact fold")
  assert(cut_lines[compact.finish + 2] == "# @assistant", "extra blank after compact fold")
  -- The marker sits above the summary: the flattening drops the history and
  -- the "Summarize everything." prompt, keeping only the summary + tail.
  local msgs = document.messages(buf)
  local roles = {}
  for _, m in ipairs(msgs) do
    roles[#roles + 1] = m.role
  end
  assert(vim.deep_equal(roles, { "system", "assistant" }), "parse roles: " .. vim.inspect(roles))
  assert(msgs[2].content == "The summary.", "surviving assistant is not the summary: " .. msgs[2].content)
end

-- A transcript edited without a blank before the summary still gets spacing.
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "# @user",
    "Summarize everything.",
    "# @assistant",
    "The summary.",
  })
  require("harness.session.maintain").cut(buf)
  assert(
    th.lines(buf):find("Summarize everything.\n\n<!-- yap:compact\n-->\n\n# @assistant", 1, true),
    "compact marker did not separate the history and summary"
  )
end

-- ── :YapCompact end-to-end: insert, send, offer, delete ────────────────
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ui
  for i, l in ipairs(lines) do
    if l:match("^# @user%s*$") then
      ui = i
      break
    end
  end
  vim.api.nvim_buf_set_lines(buf, ui - 1, -1, false, {
    "# @user",
    "",
    "original question",
    "",
    "# @assistant",
    "",
    "original answer",
    "",
  })

  local offered
  vim.ui.select = function(items, opts, cb)
    offered = { items = items, prompt = opts.prompt }
    cb(items[1]) -- "Delete history"
  end

  yap.compact()
  th.wait_until(function()
    local t = th.lines(buf)
    return t:match("The slow answer arrives in parts%.") ~= nil and not t:match("original question")
  end, "compact flow did not complete", 8000, 100)
  assert(offered and offered.items[1] == "Delete history", "delete offer not shown")
  local text = th.lines(buf)
  assert(text:match("The slow answer arrives in parts%."), "summary lost: " .. text)
  assert(text:match("# @system"), "system lost: " .. text)
  assert(text:match("# @user"), "trailing user prompt lost: " .. text)
  assert(
    frontmatter.parse(vim.fn.readfile(vim.b[buf].yap_path)).turns == 1,
    "compact delete kept the old turn count"
  )
end

-- ── Queued :YapCompact end-to-end: keep history marks a cut point ─────────
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ui
  for i, l in ipairs(lines) do
    if l:match("^# @user%s*$") then
      ui = i
      break
    end
  end
  vim.api.nvim_buf_set_lines(buf, ui - 1, -1, false, {
    "# @user",
    "",
    "original question",
    "",
    "# @assistant",
    "",
    "original answer",
    "",
  })

  local offered
  vim.ui.select = function(items, opts, cb)
    offered = { items = items, prompt = opts.prompt }
    cb(items[2]) -- "Keep history"
  end

  vim.cmd("runtime plugin/yap.lua")
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "finish this first" })
  assert(yap.send(buf), "initial turn did not start")
  vim.cmd("YapCompact Discard this instruction")
  assert(yap.winbar(buf):find(yap.config.icons.queue, 1, true), "queued compact not shown")
  vim.cmd("YapCompact")
  assert(not yap.winbar(buf):find(yap.config.icons.queue, 1, true), "cancelled compact still shown")
  vim.cmd("YapCompact Preserve decisions")
  assert(not th.lines(buf):find("Preserve decisions", 1, true), "compact edited a running turn")

  th.wait_until(function()
    return th.lines(buf):find("<!-- yap:compact", 1, true) ~= nil
  end, "queued compact keep flow did not complete", 15000, 100)
  assert(offered and offered.items[2] == "Keep history", "keep offer not shown")
  local text = th.lines(buf)
  assert(text:match("original question"), "keep history still removed the history: " .. text)
  assert(text:match("The slow answer arrives in parts%."), "summary lost: " .. text)
  assert(text:find("<!-- yap:compact", 1, true), "cut marker not inserted: " .. text)
  local answer = assert(text:find("The slow answer arrives in parts.", 1, true))
  local instructions = assert(text:find("Additional instructions: Preserve decisions", 1, true))
  assert(answer < instructions, "compact ran before the original answer")
  assert(not text:find("Discard this instruction", 1, true), "cancelled instructions were sent")
  assert(not yap.winbar(buf):find(yap.config.icons.queue, 1, true), "completed compact still shown as queued")
end

-- ── compact always adds the Tree-sitter/frontmatter-safe output constraint ──
do
  local buf = yap.new({ provider = "mock", model = "m1" })
  local original_send = yap.send
  local sent_text
  yap.send = function()
    sent_text = th.lines(buf)
  end
  yap.compact()
  yap.send = original_send
  assert(
    sent_text and sent_text:match("Do not use the colon character anywhere in the summary"),
    "compact output constraint missing: " .. tostring(sent_text)
  )
  assert(sent_text:match("Avoid YAML/frontmatter delimiters"), "frontmatter-safe constraint missing")
end

-- ── :YapCompact accepts free-form instructions alongside the built-in prompt ──
do
  vim.cmd("runtime plugin/yap.lua")
  local buf = yap.new({ provider = "mock", model = "m1" })
  local original_send = yap.send
  local sent_text
  yap.send = function()
    sent_text = th.lines(buf)
  end
  vim.cmd("YapCompact Focus on unresolved bugs and next steps")
  yap.send = original_send
  assert(sent_text:match("compact markdown summary"), "built-in prompt missing")
  assert(
    sent_text:find("Additional instructions: Focus on unresolved bugs and next steps", 1, true),
    "instructions missing"
  )
  assert(sent_text:match("Do not use the colon character anywhere in the summary"), "output constraint missing")
end

print("OK compact")
