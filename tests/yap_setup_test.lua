local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load({ plugin = true })
local wizard = require("harness.ui.setup")
local config = require("harness.config")
local path = require("harness.path").config_home() .. "/yap/settings.json"
assert(vim.fn.exists(":YapSetup") == 2)
local notifications = {}
vim.notify = function(msg)
  notifications[#notifications + 1] = msg
end
-- Keep callbacks deferred to exercise real async picker behaviour.
local pending, opts, items
vim.ui.select = function(choices, options, cb)
  items, opts, pending = choices, options, cb
end
vim.ui.input = function(options, cb)
  opts, pending = options, cb
end
config.load_models_cache = function()
  return { "openai/test-model" }
end
config.model_preview = function()
  return nil
end
local function answer(value)
  local cb = pending
  assert(cb, "no pending input")
  pending = nil
  cb(value)
end
local function contents()
  return table.concat(vim.fn.readfile(path), "\n")
end
local function begin(provider)
  pending = nil
  wizard.start()
  answer(provider or "openai")
end
local function choose_env(name)
  answer("API key environment variable")
  answer(name or "OPENAI_TEST_KEY")
  answer("openai/test-model")
end
-- Invalid JSON and structurally invalid input must remain untouched.
for _, bad in ipairs({ "{bad", "[]", '{"providers":3}', '{"providers":{"openai":3}}' }) do
  vim.fn.writefile({ bad }, path)
  wizard.start()
  if pending then
    answer("openai")
  end
  assert(not pending and contents() == bad)
end
local original =
  '{"providers":{"openai":{"base_url":"https://example.test","options":{"keep":true},"auth":"chatgpt"},"other":{"api_key_env":"OTHER"}},"mcp":{"keep":true}}'
vim.fn.writefile({ original }, path)
vim.env.OPENAI_TEST_KEY = "secret-sentinel-must-not-be-written"
begin()
assert(contents() == original, "selection must not write")
choose_env()
assert(opts.prompt:find("Credential reference: OPENAI_TEST_KEY", 1, true))
assert(not opts.prompt:find("secret-sentinel", 1, true))
assert(contents() == original, "must wait for explicit confirmation")
answer("Write settings")
local decoded = vim.json.decode(contents())
assert(decoded.providers.openai.base_url == "https://example.test" and decoded.providers.openai.options.keep)
assert(decoded.providers.openai.auth == nil and decoded.providers.openai.api_key_env == "OPENAI_TEST_KEY")
assert(decoded.providers.other.api_key_env == "OTHER" and decoded.mcp.keep)
assert(not contents():find("secret-sentinel", 1, true))
assert(yap.config.model_groups.agent == "openai/test-model")
assert(vim.fn.getfperm(path) == "rw-------")
-- Cancellation at confirmation and earlier steps must not write.
local saved = contents()
begin()
choose_env()
answer("Cancel")
assert(contents() == saved)
begin()
answer(nil)
assert(contents() == saved and not pending)
begin()
answer("API key environment variable")
answer("sk-not-an-env-name")
assert(contents() == saved and not pending)
-- Concurrent external changes must survive confirmation.
begin()
choose_env()
vim.fn.writefile({ '{"external":true}' }, path)
answer("Write settings")
assert(contents() == '{"external":true}')
-- OpenAI alone offers ChatGPT login; switching modes clears the old reference.
vim.fn.writefile({ saved }, path)
begin()
answer("ChatGPT login")
answer("Keep current model")
answer("Write settings")
decoded = vim.json.decode(contents())
assert(decoded.providers.openai.auth == "chatgpt" and decoded.providers.openai.api_key_env == nil)
assert(table.concat(notifications, "\n"):find("yap login chatgpt", 1, true))
-- First run has a verified provider list even with no model cache.
vim.fn.delete(path)
config.load_models_cache = function()
  return nil
end
wizard.start()
assert(vim.tbl_contains(items, "gemini") and not vim.tbl_contains(items, "gmi"))
answer("anthropic")
assert(opts.prompt:find("ENV VARIABLE NAME", 1, true), "Anthropic must not offer ChatGPT login")
answer("ANTHROPIC_API_KEY")
answer("Enter model ID manually")
answer("test-model")
answer("Write settings")
assert(vim.json.decode(contents()).providers.anthropic.api_key_env == "ANTHROPIC_API_KEY")
assert(yap.config.model_groups.agent == "anthropic/test-model")
vim.env.OPENAI_TEST_KEY = nil
print("OK setup: async callbacks, preservation, validation, cancellation, private write and auth modes")
