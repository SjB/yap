local M = {}

local document = require("harness.model.document")
local state = require("harness.state")
local ns = vim.api.nvim_create_namespace("yap_tool_slots")

local function position(buf, mark)
  local pos = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark, { details = true })
  if #pos == 0 or pos[3].invalid then
    return nil
  end
  return pos[1]
end

local function bounds(buf, slot)
  local first, last = position(buf, slot.header), position(buf, slot.closer)
  if not first or not last or last <= first then
    return nil
  end
  local header = vim.api.nvim_buf_get_lines(buf, first, first + #slot.lines, false)
  local closer = vim.api.nvim_buf_get_lines(buf, last, last + 1, false)[1]
  if not vim.deep_equal(header, slot.lines) or closer ~= "<!-- /yap:tool -->" then
    return nil
  end
  return first, last
end

local function decorate(turn, slot, status)
  local row = position(turn.buf, slot.header)
  if row then
    vim.api.nvim_buf_set_extmark(turn.buf, ns, row, 0, {
      id = slot.header,
      end_row = row + #slot.lines,
      right_gravity = true,
      end_right_gravity = false,
      invalidate = true,
      undo_restore = false,
      virt_text = { { " · " .. status, "YapBusyText" } },
    })
  end
  slot.status = status
end

function M.create(turn, frame)
  local buf = turn.buf
  turn.tool_slots = turn.tool_slots or {}
  local first = vim.api.nvim_buf_line_count(buf) - 1
  document.append_text(buf, frame.text)
  local lines = vim.split(frame.text, "\n", { plain = true })
  -- The backend sends a complete empty region, including its blank separator.
  local closer = assert(frame.text:find("<!-- /yap:tool -->", 1, true))
  local header = vim.split(frame.text:sub(1, closer - 2), "\n", { plain = true })
  local slot = { lines = header }
  slot.header = vim.api.nvim_buf_set_extmark(buf, ns, first, 0, {
    end_row = first + #header,
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
    undo_restore = false,
  })
  local last = first + #lines - 3
  slot.closer = vim.api.nvim_buf_set_extmark(buf, ns, last, 0, {
    end_row = last,
    end_col = #"<!-- /yap:tool -->",
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
    undo_restore = false,
  })
  turn.tool_slots[frame.slot] = slot
  decorate(turn, slot, "queued")
end

function M.running(turn, id)
  local slot = turn.tool_slots and turn.tool_slots[id]
  if slot and bounds(turn.buf, slot) then
    decorate(turn, slot, "running")
    vim.cmd.redrawstatus()
  end
end

function M.result(turn, id, text)
  local slot = turn.tool_slots and turn.tool_slots[id]
  if not slot then
    return
  end
  local _, last = bounds(turn.buf, slot)
  if last then
    local fold = require("harness.ui.fold")
    fold.before_change(turn.buf)
    local lines = vim.split(text, "\n", { plain = true })
    if lines[#lines] == "" then
      table.remove(lines)
    end
    -- Inserting before the closer briefly exposes the result outside the old
    -- native fold. Save the viewport before that edit can scroll it; restoring
    -- only after reconciliation would anchor it to the displaced fold header.
    local views = {}
    for _, win in ipairs(vim.fn.win_findbuf(turn.buf)) do
      views[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    end
    vim.api.nvim_buf_set_lines(turn.buf, last, last, false, lines)
    fold.after_append(turn.buf)
    for win, view in pairs(views) do
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview({
          topline = view.topline > last and view.topline + #lines or view.topline,
          topfill = view.topfill,
          leftcol = view.leftcol,
          skipcol = view.skipcol,
        })
      end)
    end
  end
  vim.api.nvim_buf_del_extmark(turn.buf, ns, slot.header)
  vim.api.nvim_buf_del_extmark(turn.buf, ns, slot.closer)
  turn.tool_slots[id] = nil
end

function M.finish(turn, cancelled)
  for id in pairs(turn.tool_slots or {}) do
    M.result(
      turn,
      id,
      cancelled and "Tool cancelled before a result was received.\n" or "Tool ended without a result.\n"
    )
  end
end

function M.status(buf, line)
  local turn = state.running[buf]
  for _, slot in pairs(turn and turn.tool_slots or {}) do
    local first = bounds(buf, slot)
    if first and first + 1 == line then
      return slot.status
    end
  end
end

return M
