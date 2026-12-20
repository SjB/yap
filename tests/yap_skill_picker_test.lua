vim.g.mapleader = ","
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/skills", "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.writefile({ "---", "disable-model-invocation: true", "---", "Manual skill body" }, tmp .. "/skills/manual.md")
vim.fn.writefile({ "Ordinary skill body" }, tmp .. "/skills/ordinary.md")
vim.fn.writefile({ "Wrong template body" }, tmp .. "/templates/manual.md")
yap.setup({ skills_dir = tmp .. "/skills", templates_dir = tmp .. "/templates", model_groups = th.MOCK })
local buf = yap.new()
local original_select = vim.ui.select
local choice = "manual"
vim.ui.select = function(items, opts, callback)
  assert(opts.prompt == "yap skill")
  assert(vim.deep_equal(items, { "manual", "ordinary" }), vim.inspect(items))
  callback(choice)
end
local function mapping(target, mode)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(target, mode)) do
    if map.desc == "yap: pick skill" then
      return map
    end
  end
end
assert(mapping(buf, "n").lhs == ",k")
assert(mapping(buf, "i").lhs == ",k")
mapping(buf, "n").callback()
assert(th.lines(buf):find("Manual skill body", 1, true))
assert(not th.lines(buf):find("Wrong template body", 1, true))
assert(not th.lines(buf):find("disable-model-invocation", 1, true))
local before = th.lines(buf)
choice = nil
yap.pick_skill()
assert(th.lines(buf) == before, "cancel changed the buffer")
choice = "ordinary"
local running, steer = yap.is_running, yap.steer
local steered
yap.is_running = function() return true end
yap.steer = function(target, text)
  assert(target == buf)
  steered = text
end
yap.pick_skill()
assert(steered == "Ordinary skill body")
assert(th.lines(buf) == before, "steering edited the transcript")
yap.is_running, yap.steer = running, steer
yap.scratch_toggle(buf)
local scratch = vim.api.nvim_get_current_buf()
assert(mapping(scratch, "n").lhs == ",k")
assert(mapping(scratch, "i").lhs == ",k")
choice = "manual"
mapping(scratch, "n").callback()
assert(th.lines(scratch):find("Manual skill body", 1, true))
vim.ui.select = original_select
vim.fn.delete(tmp .. "/skills", "rf")
vim.api.nvim_set_current_buf(buf)
local notices, notify = {}, vim.notify
vim.notify = function(msg) notices[#notices + 1] = msg end
yap.pick_skill()
vim.notify = notify
assert(notices[#notices]:find("no skills", 1, true))
yap.setup({ keymaps = { pick_skill = "" }, model_groups = th.MOCK })
assert(not mapping(yap.new(), "n"), "empty mapping not disabled")
yap.setup({ keymaps = { pick_skill = "gk" }, model_groups = th.MOCK })
assert(mapping(yap.new(), "n").lhs == "gk", "custom mapping not applied")
vim.fn.delete(tmp, "rf")
print("OK skill picker")
