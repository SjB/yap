local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot() -- backend discovery only
local buf = yap.new({ provider = "alpha", model = "m1" })
local captured
vim.ui.select = function(items, _, cb)
  captured = items
  cb(items[2])
end
yap.change_model()
th.wait_until(function()
  return captured ~= nil
end, "picker never opened", 5000, 100)
assert(vim.deep_equal(captured, { "alpha/m1", "alpha/m2" }), vim.inspect(captured))
assert(vim.b[buf].yap_model == "m2", "selection not applied")
-- A setup-supplied picker list cannot bypass backend discovery.
local ok_override = pcall(yap.setup, { models = { "x/y" } })
assert(not ok_override, "models override should be rejected")
print("OK picker")
