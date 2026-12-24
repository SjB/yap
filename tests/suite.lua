local MiniTest = require("mini.test")
local TESTS = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local ROOT = vim.env.YAP_ROOT or vim.fn.fnamemodify(TESTS, ":h")
local CONCURRENCY = 8
local TIMEOUT = 120000
local DEAD_URL = "http://127.0.0.1:0/v1"
local TEST_KEY = "yap-test"

local active = {}

local function kill(handle)
  if handle and not handle:is_closing() then
    pcall(handle.kill, handle, "sigkill")
  end
end

local function stop(job)
  kill(job.child)
  kill(job.mock)
  active[job] = nil
end

local function stop_all()
  for job in pairs(active) do
    stop(job)
  end
end

-- Also clean up if the runner exits before mini.test reaches post_once.
vim.api.nvim_create_autocmd("VimLeavePre", { callback = stop_all })

local function start_mock(job, script)
  local stdout, result = "", nil
  job.mock = vim.system({ "python3", TESTS .. "/" .. script .. ".py" }, {
    cwd = ROOT,
    env = { PYTHONDONTWRITEBYTECODE = "1", MOONSHOT_API_KEY = TEST_KEY },
    stdout = function(_, data)
      stdout = stdout .. (data or "")
    end,
  }, function(res)
    result = res
  end)
  -- The server prints the port after binding it. No probe, fixed port or
  -- gap between picking a free port and binding it.
  vim.wait(5000, function()
    return stdout:find("\n", 1, true) or result
  end, 10, true)
  local port = tonumber(stdout:match("^(%d+)\n"))
  assert(port and not result, script .. " failed to start: " .. (result and result.stderr or stdout))
  return "http://127.0.0.1:" .. port .. "/v1"
end

local CHILD = [[
  local home = vim.env.HOME
  local clipboard = { {}, "v" }
  local function copy(lines, regtype) clipboard = { lines, regtype } end
  local function paste() return clipboard end
  vim.g.clipboard = {
    name = "yap-test", cache_enabled = 0,
    copy = { ["+"] = copy, ["*"] = copy },
    paste = { ["+"] = paste, ["*"] = paste },
  }
  local deprecated = {}
  vim.deprecate = function(name)
    deprecated[#deprecated + 1] = name
  end
  local ok, err = xpcall(function()
    dofile(vim.env.YAP_TEST_SCRIPT)
    assert(#deprecated == 0, "deprecated Neovim APIs: " .. table.concat(deprecated, ", "))
  end, debug.traceback)
  if not ok then
    io.stderr:write(tostring(err) .. "\n")
    vim.cmd("cquit")
  else
    -- An early :quit with status 0 must not count as a pass.
    vim.fn.writefile({ "ok" }, home .. "/passed")
    vim.cmd("qa!")
  end
]]

local function spawn(case)
  local job = {}
  active[job] = true
  local ok, err = pcall(function()
    -- Neovim removes its own temp directory on exit, including tempname()
    -- children. Use the OS temp root so failed case homes really survive.
    local home = assert(vim.uv.fs_mkdtemp(vim.uv.os_tmpdir() .. "/yap-test-XXXXXX"))
    job.home = home
    local config = home .. "/.config/yap"
    vim.fn.mkdir(config, "p")
    local url = case.mock and start_mock(job, case.mock) or DEAD_URL
    vim.fn.writefile({
      vim.json.encode({
        providers = { mock = {
          base_url = url,
          api_key_env = "MOONSHOT_API_KEY",
        } },
      }),
    }, config .. "/settings.json")

    local env = vim.fn.environ()
    env.NVIM, env.NVIM_LOG_FILE, env.__NVIM_LOG_FILE_WANT = nil, nil, nil
    env.HERDR_ENV, env.HERDR_BIN_PATH, env.HERDR_PANE_ID, env.HERDR_SOCKET_PATH = nil, nil, nil, nil
    env.HOME = home
    env.XDG_CONFIG_HOME = home .. "/.config"
    env.XDG_CACHE_HOME = home .. "/.cache"
    env.XDG_STATE_HOME = home .. "/.local/state"
    env.XDG_DATA_HOME = home .. "/.local/share"
    env.YAP_ROOT, env.YAP_TEST_SCRIPT = ROOT, case.script
    env.MOONSHOT_API_KEY = TEST_KEY
    job.child = vim.system({
      vim.v.progpath,
      "--headless",
      "--clean",
      "-n",
      "--noplugin",
      "--cmd",
      "lua vim.opt.rtp:prepend(vim.env.YAP_ROOT)",
      "--cmd",
      "set lines=24 columns=80",
      "-c",
      "lua " .. CHILD,
    }, { cwd = ROOT, env = env, clear_env = true, timeout = TIMEOUT })
  end)
  if not ok then
    job.err = tostring(err)
  end
  return job
end

local function finish(job)
  local err = job.err
  if job.child then
    local res = job.child:wait(TIMEOUT)
    if res.code ~= 0 or res.signal ~= 0 then
      err = ("child exit %d (signal %d)"):format(res.code, res.signal)
    elseif vim.fn.filereadable(job.home .. "/passed") == 0 then
      err = "child exited without recording a pass"
    end
    if err then
      err = table.concat({ err, vim.trim(res.stderr), vim.trim(res.stdout) }, "\n")
    end
  end
  stop(job)
  if err then
    if job.mock then
      local stderr = job.mock:wait(1000).stderr
      if stderr and stderr ~= "" then
        err = err .. "\nProvider mock stderr:\n" .. stderr
      end
    end
    error(err .. (job.home and ("\n\n(session home kept at %s)"):format(job.home) or ""), 0)
  end
  vim.fn.delete(job.home, "rf")
end

local tier = vim.env.YAP_TEST_TIER or ""
assert(tier == "" or tier == "fast" or tier == "slow", "YAP_TEST_TIER must be fast or slow")
local filter = vim.env.YAP_TEST_FILTER or ""
local paths = vim.fn.glob(TESTS .. "/yap_*_test.lua", true, true)
for _, name in ipairs({ "yap_test", "yap_e2e_livetool", "yap_e2e_streamfold" }) do
  paths[#paths + 1] = TESTS .. "/" .. name .. ".lua"
end
table.sort(paths)

local fast, slow = {}, {}
for _, path in ipairs(paths) do
  local name = vim.fn.fnamemodify(path, ":t:r")
  local header = vim.fn.readfile(path, "", 1)[1] or ""
  local case = { name = name, script = path, tier = "fast" }
  for word in (header:match("^%-%- yap%-test:%s*(.*)$") or ""):gmatch("%S+") do
    if word == "slow" then
      case.tier = "slow"
    else
      assert(not case.mock and word:match("^mock_%w[%w_]*$"), "invalid test header in " .. path)
      case.mock = word
    end
  end
  if (tier == "" or tier == case.tier) and name:find(filter, 1, true) then
    local cases = case.tier == "fast" and fast or slow
    cases[#cases + 1] = case
  end
end

assert(#fast + #slow > 0, "no Lua test cases match the requested tier and filter")
local T = MiniTest.new_set({ hooks = { post_once = stop_all } })
local jobs, next_case = {}, 1
for i, case in ipairs(fast) do
  T[case.name] = function()
    -- mini.test visits these cases in order. Keep a window of children
    -- running ahead, but report each result under its own case name.
    while next_case <= math.min(#fast, i + CONCURRENCY - 1) do
      jobs[next_case] = spawn(fast[next_case])
      next_case = next_case + 1
    end
    local job = jobs[i]
    jobs[i] = nil
    finish(job)
  end
end
for _, case in ipairs(slow) do
  T[case.name] = function()
    finish(spawn(case))
  end
end
return T
