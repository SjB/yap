local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.laststatus = 240, 60, 2
vim.o.hidden = true
-- Distinct, non-default glyphs make hard-coded status symbols detectable.
yap.config.icons.running = "R!"
yap.config.icons.idle = "I!"
yap.config.icons.waiting = "W!"
yap.config.icons.done = "D!"
yap.config.icons.approval = "A!"
local function session(title, project, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = title })
  vim.b[buf].yap_project_cwd = project
  if parent then
    vim.b[buf].yap_agent = title
    vim.b[buf].yap_subagent_parent = parent
  end
  return buf
end
local a = session("layout-alpha", "/project/root")
local child = session("scout", "/project/child", a)
local b = session("layout-beta", "/project/other")
state.running[a] = { started_at = vim.uv.now() - 65000 }
state.live[a] = { name = "bash", since = os.time() }
state.running[child] = { started_at = vim.uv.now() - 5000 }
state.live[child] = { name = "read", since = os.time() }
guard.toggle(a)
local board, win = guard.buf(a), vim.api.nvim_get_current_win()
local function lines()
  local result = vim.api.nvim_buf_get_lines(board, 0, -1, false)
  for _, line in ipairs(result) do
    for _, word in ipairs({ "Running", "Ready", "Done", "Needs you", "Failed", "Stopped", "Idle" }) do
      assert(not line:find(word, 1, true), "status word leaked into glyph-only board: " .. line)
    end
  end
  return result
end
local function row(needle)
  for i, line in ipairs(lines()) do
    if line:find(needle, 1, true) then
      return i, line
    end
  end
  error("missing row: " .. needle .. "\n" .. th.lines(board))
end
local function col(line, text)
  local byte = assert(line:find(text, 1, true), "missing cell: " .. text .. " in " .. line)
  return vim.fn.strdisplaywidth(line:sub(1, byte - 1))
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local failures = {}
local function check(name, fn)
  local ok, err = pcall(fn)
  if not ok then
    failures[#failures + 1] = name .. ": " .. tostring(err)
  end
end
check("content-sized columns", function()
  local ai, alpha = row("layout-alpha")
  local ci, scout = row("scout")
  local bi, beta = row("layout-beta")
  assert(ai == 1 and ci == 2 and bi == 3, "unexpected headings or root separator")
  local status_col = col(alpha, "R!")
  assert(status_col == 0, "status must be the first column")
  assert(col(beta, "I!") == status_col, "root state alignment differs")
  assert(scout:find("└─ R! scout", 1, true), "child lacks connector followed by configured status")
  assert(col(scout, "R!") == 3 and scout:find("└─", 1, true) == 1, "child rail must start at column zero")
  local title_col = status_col + vim.fn.strdisplaywidth("R!") + 1
  local id_width = #assert(alpha:match("(%[.-%] )"))
  assert(col(alpha, "layout-alpha") == title_col + id_width, "title must follow status with one space")
  assert(col(beta, "layout-beta") == title_col + #assert(beta:match("(%[.-%] )")), "root titles misaligned")
  assert(col(scout, "scout") == 3 + vim.fn.strdisplaywidth("R!") + 1, "child title must follow connector and status")
  assert(col(alpha, "bash") > col(scout, "scout") + #"scout", "activity must follow the longest title")
  assert(col(scout, "read") == col(alpha, "bash"), "activity misaligned")
  local elapsed = assert(alpha:match("(%d+[smh])$"), "running time missing")
  assert(col(alpha, elapsed) == col(alpha, "bash") + #"bash" + 2, "time column stretched")
  assert(not th.lines(board):find("/project/", 1, true), "Guard must not show project paths")
  for _, line in ipairs(lines()) do
    assert(not line:match("%s$"), "row has trailing padding: " .. vim.inspect(line))
    if line:find("scout", 1, true) then
      assert(not line:find("[", 1, true), "child has redundant ID")
    end
    assert(vim.fn.strdisplaywidth(line) < 80, "short content stretches across wide window")
  end
end)
check("responsive thresholds", function()
  for _, width in ipairs({ 85, 84, 70, 69 }) do
    vim.o.columns = width
    guard.touch()
    local _, alpha = row("layout-alpha")
    assert(not alpha:find("/project/root", 1, true), "project path shown")
    assert((alpha:match("%d+[smh]") ~= nil) == (width >= 85), "elapsed threshold incorrect at " .. width)
    assert(col(alpha, "R!") == 0, "narrow layout lost leading configured glyph")
    assert(vim.fn.strdisplaywidth(alpha) <= width, "responsive row exceeds window at " .. width)
  end
end)
vim.o.columns = 240
guard.touch()
check("title cap and responsive shrink", function()
  fm.update(a, { description = string.rep("界", 40) })
  guard.touch()
  local wide = lines()[1]
  assert(col(wide, "R!") == 0, "long title moved status column")
  assert(col(wide, "bash") == vim.fn.strdisplaywidth("R!") + 2 + 45 + 2, "title cap must be 45 display columns")
  assert(not wide:find(string.rep("界", 40), 1, true), "long title not truncated")
  vim.o.columns = 50
  guard.touch()
  local narrow = lines()[1]
  assert(col(narrow, "R!") == 0, "narrow title moved status column")
  assert(col(narrow, "bash") < col(wide, "bash"), "title did not shrink")
  assert(vim.fn.strdisplaywidth(narrow) <= 50, "narrow row exceeds window")
end)
fm.update(a, { description = "layout-alpha" })
vim.o.columns = 240
guard.touch()
check("finished child has no path", function()
  state.running[child], state.live[child] = nil, nil
  state.awaiting[child] = true
  guard.touch()
  local _, loaded = row("scout")
  assert(col(loaded, "D!") == 3, "finished loaded child lost status after connector")
  assert(not loaded:find("/project/", 1, true), "loaded child shows path")
  work.remember(child, a)
  vim.api.nvim_buf_delete(child, { unload = true, force = true })
  guard.touch()
  local earlier = row("Earlier subagents · 1")
  vim.api.nvim_win_set_cursor(win, { earlier, 0 })
  key("<Tab>")
  local _, unloaded = row("scout")
  assert(unloaded:find("D!", 1, true), "unloaded child lost finished status in Earlier")
  assert(not unloaded:find("/project/", 1, true), "remembered child shows path")
end)
check("selection survives collapsed approval insertion and expansion", function()
  local before = row("layout-beta")
  vim.api.nvim_win_set_cursor(win, { before, 5 })
  local reason = "custom policy: destination needs a human review"
  state.pending_approvals[a] = {
    id = "layout-reason",
    tool = "bash",
    command = '{"command":"echo target"}',
    reason = reason,
  }
  guard.touch()
  assert(col(lines()[1], "A!") == 0, "approval glyph missing from first column")
  local approval, text = row("echo target")
  assert(text:find("$ echo target · " .. reason, 1, true), "unknown policy reason was abbreviated")
  assert(row("layout-beta") == before, "collapsed approval must remain in the session activity")
  assert(
    vim.deep_equal(vim.api.nvim_win_get_cursor(win), { row("layout-beta"), 5 }),
    "approval insertion changed selected session or column"
  )
  assert(vim.api.nvim_get_current_win() == win, "insertion stole focus")
  vim.api.nvim_win_set_cursor(win, { approval, 4 })
  key("<Tab>")
  assert(vim.trim(lines()[approval + 2]):sub(-#reason) == reason, "Tab did not reveal full unknown reason")
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { approval, 4 }), "expansion moved approval selection")
  vim.api.nvim_win_set_cursor(win, { approval + 2, 4 })
  key("<Tab>")
  assert(row("layout-beta") == before, "Tab from detail did not collapse reason")
  assert(vim.api.nvim_win_get_cursor(win)[1] == approval, "hidden reason did not fall back to command")
  guard.touch()
  assert(row("layout-beta") == before, "refresh forgot collapsed reason")
  key("za")
  assert(row("layout-beta") == before + 2, "za did not restore full reason")
  assert(lines()[approval] == text, "expansion changed compact summary")
end)

check("missing cells do not leave trailing padding", function()
  vim.b[b].yap_project_cwd = ""
  guard.touch()
  local _, beta = row("layout-beta")
  assert(not beta:match("%s$"), "idle row without project has trailing padding: " .. vim.inspect(beta))
  vim.b[b].yap_project_cwd = "/project/other"
end)
check("empty optional columns disappear", function()
  state.pending_approvals[a], state.running[a], state.live[a] = nil, nil, nil
  guard.touch()
  state.awaiting[child] = nil
  vim.b[a].yap_project_cwd, vim.b[b].yap_project_cwd = "", ""
  -- The finished child keeps its project, so collapse it out of the measured table.
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  key("<Tab>")
  guard.touch()
  local _, alpha = row("layout-alpha")
  local _, beta = row("layout-beta")
  assert(alpha:match("layout%-alpha$") and beta:match("layout%-beta$"), "empty columns leave trailing cells")
  assert(row("layout-beta") == row("layout-alpha") + 1, "single-row sessions have a blank separator")
  assert(col(alpha, "I!") == 0, "empty optional columns moved status")
  assert(
    col(alpha, "layout-alpha") == vim.fn.strdisplaywidth("I!") + 1 + #assert(alpha:match("(%[.-%] )")),
    "empty optional columns affect title position"
  )
end)
state.running[a], state.running[child] = nil, nil
assert(#failures == 0, table.concat(failures, "\n"))
print("OK Guard layout preferences")
