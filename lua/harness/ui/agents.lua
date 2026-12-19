-- Live projection of loaded subagent sessions. Closing the board never stops work.
local M = {}
local state = require("harness.state")
local config = require("harness.config")
local drawer = require("harness.ui.drawer")
local structure = require("harness.model.structure")
local boards = {}

local function text(value)
  return (tostring(value or ""):gsub("%s+", " "))
end

local function money(cost)
  return cost ~= nil and string.format("$%.4g", cost) or "unknown"
end

local function cost(buf)
  local saved = vim.b[buf].yap_session_usage or {}
  local live = state.live_usage[buf] or {}
  if saved.cost ~= nil or live.cost ~= nil then
    return (saved.cost or 0) + (live.cost or 0)
  end
end

--- Loaded descendants, including completed children; each buffer counted once.
function M.snapshot(owner)
  local children = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].yap then
      local parent = vim.b[buf].yap_subagent_parent
      if parent then
        children[parent] = children[parent] or {}
        table.insert(children[parent], buf)
      end
    end
  end
  local rows, seen = {}, { [owner] = true }
  local total, unknown = cost(owner) or 0, cost(owner) == nil and 1 or 0
  local function walk(parent, depth)
    for _, buf in ipairs(children[parent] or {}) do
      if not seen[buf] then
        seen[buf] = true
        local turn = state.running[buf]
        local status = vim.b[buf].yap_subagent_outcome or "idle"
        if turn then
          status = turn.stop_requested and "stopping" or state.pending_approvals[buf] and "approval" or "running"
        elseif state.errors[buf] then
          status = "error"
        elseif state.stopped[buf] then
          status = "cancelled"
        end
        local amount = cost(buf)
        total = total + (amount or 0)
        if amount == nil then
          unknown = unknown + 1
        end
        rows[#rows + 1] = { buf = buf, depth = depth, status = status, cost = amount }
        walk(buf, depth + 1)
      end
    end
  end
  walk(owner, 0)
  return { rows = rows, cost = total, unknown = unknown, parent_cost = cost(owner) }
end

local function render(owner, board)
  local snapshot = M.snapshot(owner)
  local suffix = snapshot.unknown > 0 and (" + unknown (" .. snapshot.unknown .. " sessions)") or ""
  local lines = {
    "AGENTS / loaded session tree",
    "Reported tree cost " .. money(snapshot.cost) .. suffix .. " | Parent " .. money(snapshot.parent_cost),
    "Provider-reported usage + live turn; external service charges excluded.",
    "Enter inspect | x stop selected (again: force) | q close, keep work running",
    "",
  }
  board.rows = {}
  for _, row in ipairs(snapshot.rows) do
    local buf = row.buf
    local provider, model = config.current_combo(buf)
    local combo = provider and model and (provider .. "/" .. model) or "unknown"
    local price = config.model_price(combo)
    local rate = price
        and price.input ~= nil
        and price.output ~= nil
        and string.format("$%g in / $%g out per 1M", price.input, price.output)
      or "rate unknown"
    local started, finished = vim.b[buf].yap_subagent_started, vim.b[buf].yap_subagent_finished
    local elapsed = started
        and string.format("%ds", math.max(0, math.floor(((finished or vim.uv.now()) - started) / 1000)))
      or "elapsed unknown"
    local task = vim.fn.strcharpart(text(vim.b[buf].yap_subagent_task), 0, 100)
    local indent = string.rep("  ", row.depth)
    local first = #lines + 1
    lines[#lines + 1] = indent
      .. string.format("%s  [%s]  %s  %s", task ~= "" and task or "(no task)", row.status, money(row.cost), elapsed)
    lines[#lines + 1] = indent .. "  " .. combo .. " | " .. rate
    local detail
    if not state.running[buf] then
      detail = text(table.concat(structure.last_answer(vim.api.nvim_buf_get_lines(buf, 0, -1, false)), " "))
    end
    if state.errors[buf] then
      detail = text(state.errors[buf])
    end
    if detail and detail ~= "" then
      lines[#lines + 1] = indent .. "  Result: " .. vim.fn.strcharpart(detail, 0, 180)
    end
    for n = first, #lines do
      board.rows[n] = buf
    end
    lines[#lines + 1] = ""
  end
  if #snapshot.rows == 0 then
    lines[#lines + 1] = "No loaded child sessions. Completed children remain here until unloaded."
  end
  vim.bo[board.buf].modifiable = true
  vim.api.nvim_buf_set_lines(board.buf, 0, -1, false, lines)
  vim.bo[board.buf].modifiable = false
end

local function stop_timer(board)
  if board.timer then
    board.timer:stop()
    board.timer:close()
    board.timer = nil
  end
end

function M.buf(owner)
  local board = boards[owner]
  return board and vim.api.nvim_buf_is_valid(board.buf) and board.buf or nil
end

function M.touch(owner)
  local board = boards[owner]
  if board and vim.api.nvim_buf_is_valid(owner) and M.buf(owner) then
    local selection = {}
    for _, win in ipairs(vim.fn.win_findbuf(board.buf)) do
      selection[win] = board.rows[vim.api.nvim_win_get_cursor(win)[1]]
    end
    render(owner, board)
    -- A finished row can gain a result line. Keep x aimed at the same child.
    for win, child in pairs(selection) do
      local line = vim.api.nvim_win_get_cursor(win)[1]
      if board.rows[line] ~= child then
        local found = false
        for n = 1, vim.api.nvim_buf_line_count(board.buf) do
          if board.rows[n] == child then
            vim.api.nvim_win_set_cursor(win, { n, 0 })
            found = true
            break
          end
        end
        if not found then
          vim.api.nvim_win_set_cursor(win, { 1, 0 })
        end
      end
    end
  end
end

function M.forget(owner)
  local board = boards[owner]
  if not board then
    return
  end
  stop_timer(board)
  boards[owner] = nil
  if vim.api.nvim_buf_is_valid(board.buf) then
    vim.api.nvim_buf_delete(board.buf, { force = true })
  end
end

function M.toggle(buf)
  local harness = require("harness")
  local owner = harness.session_of(buf or vim.api.nvim_get_current_buf())
  if not owner then
    return
  end
  local board = boards[owner]
  if board and M.buf(owner) and #vim.fn.win_findbuf(board.buf) > 0 then
    stop_timer(board)
    drawer.close(board.buf, owner)
    return
  end
  if not board or not M.buf(owner) then
    board = { buf = vim.api.nvim_create_buf(false, true), rows = {} }
    boards[owner] = board
    vim.api.nvim_buf_set_name(board.buf, "Yap Agents #" .. owner)
    vim.b[board.buf].yap_owner = owner
    vim.bo[board.buf].bufhidden = "hide"
    vim.bo[board.buf].modifiable = false
    vim.keymap.set("n", "q", function()
      M.toggle(owner)
    end, { buffer = board.buf, desc = "Close agents board" })
    vim.keymap.set("n", "x", function()
      local child = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
      if child and vim.api.nvim_buf_is_valid(child) and state.running[child] then
        harness.stop(child)
        M.touch(owner)
      end
    end, { buffer = board.buf, desc = "Stop selected agent" })
    vim.keymap.set("n", "<CR>", function()
      local child = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
      if child and vim.api.nvim_buf_is_valid(child) then
        local anchor = drawer.owner_window(owner)
        if anchor then
          vim.api.nvim_set_current_win(anchor)
        end
        harness.open(vim.b[child].yap_path)
      end
    end, { buffer = board.buf, desc = "Inspect agent transcript" })
    vim.api.nvim_create_autocmd({ "BufHidden", "BufWipeout" }, {
      buffer = board.buf,
      callback = function()
        stop_timer(board)
      end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = owner,
      once = true,
      callback = function()
        M.forget(owner)
      end,
    })
  end
  local anchor = drawer.owner_window(owner)
  local width = vim.api.nvim_win_get_width(anchor or 0)
  local win = vim.api.nvim_open_win(
    board.buf,
    true,
    { split = "right", win = anchor or 0, width = math.max(1, math.floor(width * 0.45)) }
  )
  drawer.style(win)
  render(owner, board)
  vim.api.nvim_win_set_cursor(win, { #M.snapshot(owner).rows > 0 and 6 or 1, 0 })
  board.timer = vim.uv.new_timer()
  board.timer:start(
    500,
    500,
    vim.schedule_wrap(function()
      if
        boards[owner] ~= board
        or not vim.api.nvim_buf_is_valid(owner)
        or not M.buf(owner)
        or #vim.fn.win_findbuf(board.buf) == 0
      then
        stop_timer(board)
        return
      end
      M.touch(owner)
    end)
  )
end

return M
