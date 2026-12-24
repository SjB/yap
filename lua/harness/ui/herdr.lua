local M = {}
local state = require("harness.state")

local scheduled, in_flight, closing
local target, reported, failure
local seq = 0

function M.available()
  if vim.env.HERDR_ENV ~= "1" then
    return nil
  end
  local bin, pane, socket = vim.env.HERDR_BIN_PATH, vim.env.HERDR_PANE_ID, vim.env.HERDR_SOCKET_PATH
  if not bin or bin == "" or not pane or pane == "" or not socket or socket == "" then
    return nil, "Herdr pane environment is incomplete; launch Neovim directly in a Herdr pane."
  end
  if vim.fn.executable(bin) ~= 1 then
    return nil, "HERDR_BIN_PATH is not executable; check the Herdr installation."
  end
  return { bin = bin, pane = pane, socket = socket }
end

function M.failure()
  return failure
end

local function command(t, status)
  local sec, usec = vim.uv.gettimeofday()
  seq = math.max(seq + 1, sec * 1000000 + usec)
  local args = {
    t.bin, "pane", status and "report-agent" or "release-agent", t.pane,
    "--source", "yap", "--agent", "yap", "--seq", string.format("%.0f", seq),
  }
  if status then
    vim.list_extend(args, { "--state", status })
  end
  return args
end

local function status()
  local active = false
  for buf in pairs(state.running) do
    if state.pending_approvals[buf] then
      return "blocked"
    end
    active = true
  end
  return active and "working" or "idle"
end

local function release()
  closing = true
  if target then
    pcall(function()
      vim.system(command(target), { env = { HERDR_SOCKET_PATH = target.socket }, timeout = 250 }):wait(250)
    end)
    target = nil
  end
end

function M.refresh()
  if closing or scheduled or in_flight or require("harness").config.herdr == false then
    return
  end
  if not target and (vim.env.HERDR_ENV ~= "1" or not next(state.sessions)) then
    return
  end
  scheduled = true
  vim.schedule(function()
    scheduled = false
    if closing or require("harness").config.herdr == false then
      return
    end
    local t = target or M.available()
    if not t then
      return
    end
    local current = status()
    if current == reported then
      return
    end
    if not target then
      vim.api.nvim_create_autocmd("VimLeavePre", { once = true, callback = release })
    end
    target, in_flight = t, true
    local ok = pcall(vim.system, command(t, current), {
      env = { HERDR_SOCKET_PATH = t.socket },
      timeout = 500,
    }, vim.schedule_wrap(function(result)
      in_flight = false
      reported = result.code == 0 and current or nil
      failure = result.code ~= 0 and ("Herdr status report exited with code %d."):format(result.code) or nil
      if status() ~= current then
        M.refresh()
      end
    end))
    if not ok then
      in_flight, reported, failure = false, nil, "Could not launch the Herdr status command."
    end
  end)
end

return M
