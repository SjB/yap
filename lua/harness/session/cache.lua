local M = { AGE_DAYS = 30 }

local uv = vim.uv
local paths = require("harness.path")
local state = require("harness.state")

local function under(path, root)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

-- Refuse symlinks in every ancestor, not just the final directory. Never
-- resolve a cache symlink into a writable data/assets tree.
local function plain_dir(path)
  if path:sub(1, 1) ~= "/" then
    return false
  end
  local part = ""
  for name in path:gmatch("[^/]+") do
    part = part .. "/" .. name
    local st = uv.fs_lstat(part)
    if not st or st.type ~= "directory" then
      return false
    end
  end
  return true
end

local function children(path)
  local scan = uv.fs_scandir(path)
  if not scan then
    return nil
  end
  local names = {}
  while true do
    local name = uv.fs_scandir_next(scan)
    if not name then
      break
    end
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

-- Require a real mirrored session, rather than treating arbitrary cache
-- directories (or orphaned caches without session evidence) as disposable.
local function session_dir(data)
  if not plain_dir(data) then
    return false
  end
  local names = children(data)
  if not names then
    return false
  end
  for _, name in ipairs(names) do
    if name == "audit.jsonl" or (name:match("%.md$") and name ~= "notes.md") then
      local st = uv.fs_lstat(data .. "/" .. name)
      if st and st.type == "file" then
        return true
      end
    end
  end
  return false
end

local function active_caches()
  local active = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[buf].yap or state.sessions[buf] or state.running[buf] or state.servers[buf] then
      local ok, cache = pcall(paths.cache_dir, buf)
      if not ok then
        return nil -- Fail closed when an active session cannot be identified.
      end
      active[vim.fs.normalize(cache)] = true
    else
      -- A transcript opened with :edit may not have been adopted as a Yap
      -- buffer yet. Protect its mirrored directory (and open sidecars) too.
      local name = vim.api.nvim_buf_get_name(buf)
      if paths.under_sessions_root(name) then
        local data = vim.b[buf].yap_data_dir or vim.fn.fnamemodify(name, ":h")
        active[vim.fs.normalize(paths.cache_dir_for(data))] = true
      end
    end
  end
  return active
end

local function overlaps_active(path, active)
  for cache in pairs(active) do
    if under(cache, path) or under(path, cache) then
      return true
    end
  end
  return false
end

-- Collect a postorder deletion plan only when ALL nodes are old and plain.
-- An unreadable child, symlink, special file or mount point skips the whole
-- cache. Root mtime alone misses writes to existing files deep in a build.
local function old_tree(path, cutoff, device, plan)
  local st = uv.fs_lstat(path)
  if not st or st.dev ~= device or st.mtime.sec >= cutoff then
    return false
  end
  if st.type == "directory" then
    local names = children(path)
    if not names then
      return false
    end
    for _, name in ipairs(names) do
      if not old_tree(path .. "/" .. name, cutoff, device, plan) then
        return false
      end
    end
  elseif st.type ~= "file" then
    return false
  end
  plan[#plan + 1] = { path = path, stat = st }
  return true
end

local function remove(plan)
  -- Check identity again before each operation; never use recursive delete,
  -- which could follow a replaced ancestor. Concurrent changes fail closed.
  for _, node in ipairs(plan) do
    local parent = vim.fn.fnamemodify(node.path, ":h")
    local st = uv.fs_lstat(node.path)
    local prev = node.stat
    if not plain_dir(parent) or not st or st.ino ~= prev.ino or st.dev ~= prev.dev or st.type ~= prev.type then
      return nil, "cache changed during cleanup: " .. node.path
    end
    if st.type == "file" and (st.mtime.sec ~= prev.mtime.sec or st.mtime.nsec ~= prev.mtime.nsec) then
      return nil, "cache changed during cleanup: " .. node.path
    end
    local ok, err
    if st.type == "directory" then
      ok, err = uv.fs_rmdir(node.path)
    else
      ok, err = uv.fs_unlink(node.path)
    end
    if not ok then
      return nil, err
    end
  end
  return true
end

--- Explicit, synchronous cleanup. No timers and no writes in dry-run mode.
--- Only caches with mirrored session evidence are eligible; assets and
--- transcripts are never deleted. Open/hidden/running local sessions survive.
function M.clean(delete)
  -- Derive the cache root through the existing XDG mapping, without adding
  -- another cache-home policy or accepting a user-supplied cleanup path.
  local data_root = vim.fs.normalize(paths.sessions_root())
  local probe = paths.cache_dir_for(data_root .. "/__yap_clean_probe__")
  local root = vim.fs.normalize(vim.fn.fnamemodify(probe, ":h"))
  local result = { paths = {}, deleted = {}, errors = {} }
  if under(root, data_root) or under(data_root, root) then
    return nil, "cache and session data roots overlap; refusing cleanup"
  end
  if not uv.fs_lstat(root) then
    return result
  end
  if not plain_dir(root) or not plain_dir(data_root) then
    return nil, "cache or session root has a symlink or is not a directory"
  end
  local active = active_caches()
  if not active then
    return nil, "cannot identify an active session cache; refusing cleanup"
  end
  local cutoff = os.time() - M.AGE_DAYS * 86400
  local function visit(dir, rel)
    if rel ~= "" and session_dir(data_root .. "/" .. rel) then
      if not overlaps_active(dir, active) then
        local st = uv.fs_lstat(dir)
        local plan = {}
        if st and old_tree(dir, cutoff, st.dev, plan) then
          result.paths[#result.paths + 1] = dir
          if delete then
            local ok, err = remove(plan)
            if ok then
              result.deleted[#result.deleted + 1] = dir
            else
              result.errors[#result.errors + 1] = tostring(err)
            end
          end
        end
      end
      return -- Never discover a second session inside a session's scratch.
    end
    for _, name in ipairs(children(dir) or {}) do
      local child = dir .. "/" .. name
      local child_rel = rel == "" and name or rel .. "/" .. name
      local st = uv.fs_lstat(child)
      if name ~= "assets" and st and st.type == "directory" and plain_dir(data_root .. "/" .. child_rel) then
        visit(child, child_rel)
      end
    end
  end
  visit(root, "")
  return result
end

function M.command(delete)
  local result, err = M.clean(delete)
  if not result then
    vim.notify("yap: " .. err, vim.log.levels.WARN)
    return
  end
  local lines = {
    string.format(
      "yap: %s %d session cache(s) older than %d days%s",
      delete and "deleted" or "would delete",
      delete and #result.deleted or #result.paths,
      M.AGE_DAYS,
      delete and "" or " (dry run; :YapCleanCache! deletes)"
    ),
  }
  vim.list_extend(lines, delete and result.deleted or result.paths)
  vim.list_extend(lines, result.errors)
  vim.notify(table.concat(lines, "\n"), #result.errors > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end

return M
