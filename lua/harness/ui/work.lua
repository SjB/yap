local M = {}

local state = require("harness.state")
local util = require("harness.util")
local picker = require("harness.ui.picker")
local session = require("harness.session")
local frontmatter = require("harness.model.frontmatter")
local remembered = {}

local function loaded(buf)
  return vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].yap
end

--- Retain a child's identity and outcome, never its conversation or tool history.
function M.remember(child, parent)
  remembered[child] = {
    parent = parent,
    label = vim.b[child].yap_agent or session.live_label(child, parent),
    path = session.display_path(child),
    project = vim.b[child].yap_project_cwd,
    status = picker.state(child),
  }
end

--- Release retained children when their parent closes (also safe for a child).
function M.forget(buf)
  local meta = remembered[buf]
  if not meta or not loaded(meta.parent) then
    remembered[buf] = nil
  end
  for child, meta in pairs(remembered) do
    if meta.parent == buf then
      remembered[child] = nil
    end
  end
end

local function plain(text)
  return tostring(text):gsub("%s+", " ")
end

local function activity(node, name, text, hl)
  node.children[#node.children + 1] = {
    key = node.key .. ":" .. name,
    kind = "activity",
    buf = node.buf,
    owner = node.owner,
    depth = node.depth + 1,
    text = plain(text),
    hl = hl,
    children = {},
  }
end

local function details(node, parent)
  local buf = node.buf
  local live = not state.pending_approvals[buf] and state.running[buf] and state.live[buf]
  if live then
    local ms = live.since and math.max(0, os.time() - live.since) * 1000 or live.ms or 0
    local name = live.name or "tool"
    if name:match("^subagent ·") then
      name = "Waiting for subagent"
    end
    activity(node, "tool", name .. string.format(" · %.0fs", ms / 1000))
  end
  local id = vim.b[buf].yap_subagent_id
  local phase = parent and state.subagent_phase[parent]
  if state.running[buf] and not state.pending_approvals[buf] and not live and phase and phase[id] then
    local status, detail = phase[id]:match("^([^|]+)|?(.*)$")
    activity(node, "phase", status == "text" and "Writing response" or detail ~= "" and detail or status)
  end
  local retry = state.retrying[buf]
  if retry then
    activity(node, "retry", string.format("retry %s/%s", retry.attempt, retry.of), "YapNeeds")
  end
  if state.errors[buf] then
    activity(node, "error", state.errors[buf], "YapError")
  end
  local scratch = vim.b[buf].yap_scratch
  local queued = scratch and vim.api.nvim_buf_is_valid(scratch) and vim.b[scratch].yap_queue_armed
  for _, marker in ipairs({
    { "steer", state.steer[buf] },
    { "queue", queued },
    { "clear", state.clear_queued[buf] },
    { "compact", state.compact_queued[buf] },
    { "model switch", state.model_switch[buf] },
  }) do
    if marker[2] ~= nil and marker[2] ~= false then
      activity(node, marker[1], marker[1] .. " pending", "YapNeeds")
    end
  end
end

--- Ordered nested nodes: {key, kind, buf, depth, text, hl?, children}.
--- Session nodes also expose status and (roots only) auto_accept. Roots and
--- siblings sort by buffer ID; current activities precede child sessions.
--- No windows, filesystem reads, timers, or finished tool history.
function M.rows()
  local open, by_dir, parents, nodes = {}, {}, {}, {}
  for buf in pairs(state.sessions) do
    if loaded(buf) then
      local e = frontmatter.end_line(buf)
      local fm = e and frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, e, false)) or {}
      fm = fm or {}
      if vim.b[buf].yap_kind ~= "eval" and fm.kind ~= "eval" then
        open[buf] = fm
        local path = vim.b[buf].yap_path or session.display_path(buf)
        by_dir[vim.fs.normalize(vim.fn.fnamemodify(path, ":h"))] = buf
      end
    end
  end
  for buf, fm in pairs(open) do
    local parent = vim.b[buf].yap_subagent_parent
    if not open[parent] then
      parent = fm.subagent_parent and by_dir[vim.fs.normalize(fm.subagent_parent)]
    end
    if parent and parent ~= buf then
      M.remember(buf, parent)
      parents[buf] = parent
    end
    nodes[buf] = true
  end
  for child, meta in pairs(remembered) do
    if not nodes[child] and open[meta.parent] then
      nodes[child], parents[child] = true, meta.parent
    end
  end
  -- Malformed parent links must not hide sessions or recurse forever.
  for buf in pairs(parents) do
    local seen, p = { [buf] = true }, parents[buf]
    while p do
      if seen[p] then
        parents[buf] = nil
        break
      end
      seen[p], p = true, parents[p]
    end
  end
  local ids = vim.tbl_keys(nodes)
  table.sort(ids)
  local roots = {}
  local function build(buf, depth, owner)
    owner = owner or buf
    local parent = parents[buf]
    local status = open[buf] and picker.state(buf) or remembered[buf].status
    if state.pending_approvals[buf] then
      status = "approval"
    end
    local label = open[buf] and (vim.b[buf].yap_agent or session.live_label(buf, parent)) or remembered[buf].label
    local node = {
      key = "session:" .. buf,
      kind = "session",
      buf = buf,
      owner = owner,
      depth = depth,
      path = open[buf] and session.display_path(buf) or remembered[buf].path,
      status = status,
      project = open[buf] and vim.b[buf].yap_project_cwd or (remembered[buf] and remembered[buf].project),
      children = {},
    }
    if not parent then
      node.auto_accept = state.auto_accept[buf] == true
    end
    if open[buf] then
      details(node, parent)
    end
    for _, child in ipairs(ids) do
      if parents[child] == buf then
        local child_node = build(child, depth + 1, owner)
        node.children[#node.children + 1] = child_node
        if child_node.status == "approval" then
          node.status = "approval"
        end
      end
    end
    node.text = plain(label)
    local turn = state.running[buf]
    node.elapsed = turn and turn.started_at and util.since(math.max(0, (vim.uv.now() - turn.started_at) / 1000)) or ""
    local activity_text = {}
    for _, child in ipairs(node.children) do
      if child.kind == "activity" then
        local text = child.text:gsub(" · %d+s$", "")
        if text ~= "" then
          activity_text[#activity_text + 1] = text
        end
      end
    end
    node.activity = table.concat(activity_text, "; ")
    if node.activity == "" and turn and not state.pending_approvals[buf] then
      node.activity = "Working"
    end
    local approval = state.pending_approvals[buf]
    if approval then
      node.activity = (approval.tool or "tool") .. " approval" .. (node.activity ~= "" and "; " .. node.activity or "")
    end
    return node
  end
  for _, buf in ipairs(ids) do
    if not parents[buf] then
      roots[#roots + 1] = build(buf, 0)
    end
  end
  return roots
end

function M.refresh_needed()
  for buf in pairs(state.sessions) do
    if loaded(buf) and state.running[buf] then
      return true
    end
  end
  return false
end

return M
