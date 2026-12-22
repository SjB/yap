local M = {}

local state = require("harness.state")
local picker = require("harness.ui.picker")
local session = require("harness.session")
local drawer = require("harness.ui.drawer")
local bar = require("harness.ui.bar")
local audit = require("harness.client.audit")
local guard = require("harness.ui.guard")
local buffers = require("harness.session.buffers")

local editing_windows = {} -- tab -> most recently visited normal windows

local function normal_window(win, tab)
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_tabpage(win) ~= tab then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.api.nvim_win_get_config(win).relative == ""
    and vim.bo[buf].buftype == ""
    and not vim.b[buf].yap_owner
end

local function remember_editing_window()
  local win, tab = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_tabpage()
  if not normal_window(win, tab) then
    return
  end
  local recent = editing_windows[tab] or {}
  for i = #recent, 1, -1 do
    if recent[i] == win or not normal_window(recent[i], tab) then
      table.remove(recent, i)
    end
  end
  table.insert(recent, 1, win)
  editing_windows[tab] = recent
end

vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter", "WinLeave" }, {
  group = vim.api.nvim_create_augroup("YapInspectWindow", { clear = true }),
  callback = remember_editing_window,
})
remember_editing_window()

local function inspection_window()
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(editing_windows[tab] or {}) do
    if normal_window(win, tab) then
      return win
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if normal_window(win, tab) then
      return win
    end
  end
  vim.cmd("aboveleft new")
  return vim.api.nvim_get_current_win()
end

local function harness()
  return require("harness")
end

--- The session buffer a yap panel belongs to: a session buffer itself, the
--- live tail's owning session, or the scratch/guard board's recorded
--- `yap_owner`. Returns nil for a buffer that is not part of any session.
function M.session_of(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  if vim.b[buf].yap then
    return buf
  end
  for owner, t in pairs(audit.views()) do
    if t.bufnr == buf and vim.api.nvim_buf_is_valid(owner) and vim.b[owner].yap then
      return owner
    end
  end
  local owner = vim.b[buf].yap_owner
  if owner and vim.api.nvim_buf_is_valid(owner) and vim.b[owner].yap then
    return owner
  end
  return nil
end

--- The session's live tail buffer, or nil before it has been created (used to
--- detect whether the tail is on screen without forcing it into existence).
function M.tail_buffer(buf)
  local t = audit.view(buf)
  return t and t.bufnr or nil
end

--- Open the session's live tool tail (live()): one persistent read-only
--- buffer that follows the running tool's output. Opens even before any tool
--- has run (an empty tail that fills as tools execute). The tail stacks below
--- the guard board when it is open in this tab, else below the session window
--- — the canonical session → guard → log column. Guard may pass its current
--- window as the anchor when the selected session belongs to another tree.
function M.live(buf, anchor)
  buf = buf or vim.api.nvim_get_current_buf()
  local owner = M.session_of(buf)
  if not owner then
    vim.notify("yap: live tool tail needs a yap session", vim.log.levels.WARN)
    return
  end

  local t = audit.ensure(owner)
  anchor = anchor or drawer.win_in_tab(guard.buf(owner), vim.api.nvim_get_current_tabpage())
  local split = "below"
  if not anchor then
    anchor = drawer.owner_window(owner)
  end

  if not drawer.open_at(t.bufnr, drawer.half_screen(anchor), nil, split, anchor) then
    return
  end
  audit.refresh(owner) -- a rule drawn while hidden may not match this window's width
  -- The session label rides a window-local winbar and the shortcuts a
  -- statusline, mirroring the guard board's chrome.
  vim.api.nvim_set_option_value(
    "winbar",
    "%!v:lua.require'harness.client.audit'.winbar()",
    { win = 0, scope = "local" }
  )
  vim.api.nvim_set_option_value("statusline", " " .. bar.esc(audit.hints()) .. " ", { win = 0, scope = "local" })
  if harness().config.keymaps.live ~= "" then
    vim.keymap.set("n", harness().config.keymaps.live, function()
      M.live(t.bufnr)
    end, { buf = t.bufnr, silent = true, desc = "yap: toggle live tool output" })
  end
  vim.keymap.set("n", "q", function()
    M.live(t.bufnr)
  end, { buf = t.bufnr, silent = true, desc = "yap: close tail viewer" })
  if harness().config.keymaps.guard ~= "" then
    vim.keymap.set("n", harness().config.keymaps.guard, function()
      guard.toggle()
    end, { buf = t.bufnr, silent = true, desc = "yap: guard board" })
  end
  vim.keymap.set("n", "Y", function()
    audit.copy_command(owner, vim.api.nvim_win_get_cursor(0)[1])
  end, { buf = t.bufnr, silent = true, desc = "yap: copy bash command" })
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(t.bufnr), 0 })
end

--- Focus the matching tool region in the session. The audit records calls
--- even if the user later edits their transcript, so a missing region simply
--- leaves the session cursor where it was. `call` is the { id, occurrence }
--- of the tool call to reveal.
local function focus_approval_call(buf, call, win)
  if not call then
    return
  end
  win = win or vim.fn.win_findbuf(buf)[1]
  if not win then
    return
  end
  local seen = 0
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, detail in ipairs(require("harness.model.structure").parse(buf).regions) do
    if detail.kind == "tool" then
      local id
      for i = detail.start, math.min(detail.start + 4, #lines) do
        id = lines[i]:match('"id"%s*:%s*"([^"\\]+)"')
        if id or lines[i]:find("-->", 1, true) then
          break
        end
      end
      if id == call.id then
        seen = seen + 1
        if seen == call.occurrence then
          -- A guard-board inspection wins over tail-following for this turn.
          local turn = state.running[buf]
          local paused = turn and turn.paused_follow
          if paused then
            paused[win] = true
          end
          vim.api.nvim_win_call(win, function()
            vim.api.nvim_win_set_cursor(win, { detail.start, 0 })
            vim.cmd("normal! zvzz")
          end)
          return
        end
      end
    end
  end
end
--- Open a session and focus the tool region a guard row points at. `call` is
--- the { id, occurrence } of the tool call (nil for rows without one). The
--- guard board's Inspect action uses this for rows loaded from disk, whether
--- or not the session is already open.
function M.reveal_call(path, call)
  local source = vim.api.nvim_get_current_buf()
  local owner = vim.b[source].yap_owner
  local target
  if owner and guard.buf(owner) == source then
    target = inspection_window()
    vim.api.nvim_set_current_win(target)
  end
  local buf = vim.fn.bufnr(path)
  if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
    if target then
      buffers.switch_buf(buf)
    else
      buffers.focus_buf(buf)
    end
    buffers.adopt(buf, path)
    if target then
      require("harness.ui.winbar").apply(target)
    end
  else
    buf = buffers.open(path)
  end
  focus_approval_call(buf, call, target)
end

--- The open buffer for a saved session path, or nil when it is closed (its
--- buffer absent or not loaded). The picker treats a row as open on the same
--- condition, so every per-path annotation below shares this lookup.
local function saved_session_buffer(path)
  local normalized = vim.fs.normalize(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].yap then
      local name = vim.b[buf].yap_path or vim.api.nvim_buf_get_name(buf)
      if name ~= "" and vim.fs.normalize(name) == normalized then
        return buf
      end
    end
  end
end

--- Live picker status glyph for a saved session, or nil when it is closed.
local function saved_session_status(path)
  local buf = saved_session_buffer(path)
  return buf and picker.status(buf) or nil
end

--- Live picker state token for a saved session, or nil when it is closed.
local function saved_session_state(path)
  local buf = saved_session_buffer(path)
  return buf and picker.state(buf) or nil
end

--- Elapsed seconds of the in-progress turn for a saved session, or nil when
--- its buffer is closed or not running.
local function saved_session_running_sec(path)
  local buf = saved_session_buffer(path)
  if buf then
    local turn = state.running[buf]
    if turn and turn.started_at then
      return math.max(0, math.floor((vim.uv.now() - turn.started_at) / 1000))
    end
  end
end

--- Pick a session and open it (scope "cwd"|"all": R-session-is-file).
function M.sessions(scope)
  session.pick({
    scope = scope,
    status = saved_session_status,
    state = saved_session_state,
    running = saved_session_running_sec,
  }, function(path)
    buffers.open(path)
  end)
end
return M
