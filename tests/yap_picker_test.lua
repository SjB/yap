-- yap-test: mock_models
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
-- Alpha answers from the case's mock. Zeta is unreachable; discovery has
-- to merge results across providers even when one fails.
local settings = vim.env.XDG_CONFIG_HOME .. "/yap/settings.json"
local config = vim.json.decode(table.concat(vim.fn.readfile(settings), "\n"))
config.providers.alpha = config.providers.mock
config.providers.mock = nil
config.providers.zeta = { base_url = "http://127.0.0.1:0/v1", api_key_env = "MOONSHOT_API_KEY" }
vim.fn.writefile({ vim.json.encode(config) }, settings)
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
