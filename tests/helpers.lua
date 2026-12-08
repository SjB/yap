-- Shared scaffolding for the test scripts beside this file.
--
-- Every script here used to open with the same three or four lines — resolve
-- the checkout, put it on 'runtimepath', load the module and call setup() —
-- and then repeat the same buffer-text and polling idioms throughout. This is
-- that scaffolding, once.
--
-- tests/suite.lua runs each script with `dofile` in a child Neovim, so a file
-- next to it has no module name on 'runtimepath' (Neovim only searches `lua/`
-- there). Every script therefore loads this file by path:
--
--   local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
--   local yap = th.boot({ model_groups = th.MOCK })
--
-- Loading it is itself the preamble's first step — ROOT resolved and the
-- checkout ahead of an installed copy on 'runtimepath' — so a script that
-- only needs a submodule still loads it and then requires what it needs.
local M = {}

--- The checkout root: $YAP_ROOT when the runner set it (tests/fast.sh and
--- tests/run.sh do), the working directory otherwise.
M.ROOT = vim.env.YAP_ROOT or vim.fn.getcwd()

--- The agent binary the suite builds into the cache dir (tests/run.sh
--- exports $YAP_BIN); fall back to a ./yap next to the checkout when a script
--- is run without the runner.
M.BIN = vim.env.YAP_BIN or (M.ROOT .. "/yap")

--- The model group that answers from the case's own mock provider: what most
--- scripts pin so the agent, flash and title calls all land on that mock.
M.MOCK = { agent = "mock/m1", flash = "" }

local on_rtp = false

--- Put the checkout in front of 'runtimepath'. Loading this file does it;
--- `load` and `boot` call it again, and a script that sources plugin/yap.lua
--- before loading the module needs it first.
function M.rtp()
  if not on_rtp then
    on_rtp = true
    vim.opt.rtp:prepend(M.ROOT)
  end
end

--- The checkout on 'runtimepath' and the harness module loaded, before
--- setup(). Options:
---   plugin  source plugin/yap.lua first, for the `:Yap*` commands the
---           user-facing flows go through
---   reload  forget a `harness` module an installed copy may have left in
---           package.loaded before the checkout was on 'runtimepath'
function M.load(opts)
  opts = opts or {}
  M.rtp()
  if opts.plugin then
    vim.cmd("runtime! plugin/yap.lua")
  end
  if opts.reload then
    package.loaded.harness = nil
  end
  return require("harness")
end

--- The whole preamble: `load`, then `yap.setup(opts)`. `opts` is the setup()
--- table, passed through as given, except that `bin` defaults to the binary
--- the suite builds into the cache dir (M.BIN; a script that wants another
--- one, a mock or a missing path, passes `bin`). `plugin` and `reload` are
--- helpers-only and never reach setup().
function M.boot(opts)
  opts = opts or {}
  local setup_opts = {}
  for key, value in pairs(opts) do
    if key ~= "plugin" and key ~= "reload" then
      setup_opts[key] = value
    end
  end
  local yap = M.load(opts)
  if setup_opts.bin == nil then
    setup_opts.bin = M.BIN
  end
  yap.setup(setup_opts)
  return yap
end

--- The buffer's text, joined the way the assertions here compare it. `last`
--- limits the range: `th.lines(buf, 8)` is the first eight lines.
function M.lines(buf, last)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, last or -1, false), "\n")
end

--- Poll `pred` until it returns true, then return; raise `msg` when it never
--- does. The wait half of `assert(vim.wait(timeout, pred, interval), msg)`,
--- with the interval most of these waits use (50ms: a streamed turn flushes
--- far faster than that).
function M.wait_until(pred, msg, timeout, interval)
  if not vim.wait(timeout or 10000, pred, interval or 50) then
    error(msg or "condition never became true", 0)
  end
end

--- The decoded `yap:event` markers in `text`, in order. A marker is one
--- display-only HTML comment line: `<!-- yap:event {…} -->`.
function M.events(text)
  local out = {}
  for json in text:gmatch("<!%-%- yap:event (%b{}) %-%->") do
    local ok, marker = pcall(vim.json.decode, json)
    if ok then
      out[#out + 1] = marker
    end
  end
  return out
end

--- The first marker of `kind`, or nil. Several features write into one tool
--- region (a program badge, a guard decision, a stop), so a caller picks its
--- marker by type rather than by position in the transcript.
function M.event(text, kind)
  for _, marker in ipairs(M.events(text)) do
    if marker.type == kind then
      return marker
    end
  end
end

M.rtp()

return M
