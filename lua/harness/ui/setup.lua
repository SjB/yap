-- Guided provider setup. Store credential references only, never key values.
local M = {}
local paths = require("harness.path")
local config = require("harness.config")
local providers = { "openai", "anthropic", "gemini", "deepseek" }
local env_names = {
  openai = "OPENAI_API_KEY",
  anthropic = "ANTHROPIC_API_KEY",
  gemini = "GEMINI_API_KEY",
  deepseek = "DEEPSEEK_API_KEY",
}

local function read(path)
  local file, err = io.open(path, "r")
  if not file then
    if not vim.uv.fs_stat(path) then
      return nil
    end
    error(err)
  end
  local content = file:read("*a")
  file:close()
  return content
end

local function object(value)
  return type(value) == "table" and (#value == 0) and value ~= vim.NIL
end

--- Async vim.ui callbacks work with builtin and third-party pickers.
function M.start()
  local path = paths.config_home() .. "/yap/settings.json"
  local ok, original = pcall(read, path)
  if not ok then
    vim.notify("yap: could not read settings.json", vim.log.levels.ERROR)
    return
  end
  local settings = vim.empty_dict()
  if original then
    local decoded_ok, decoded = pcall(vim.json.decode, original)
    if
      not decoded_ok
      or not original:match("^%s*{")
      or not object(decoded)
      or (decoded.providers ~= nil and not object(decoded.providers))
    then
      vim.notify("yap: invalid settings.json object; fix it before running :YapSetup", vim.log.levels.ERROR)
      return
    end
    settings = decoded
  end
  vim.ui.select(providers, { prompt = "Yap setup: provider" }, function(provider)
    if not provider then
      return
    end
    local existing = (settings.providers or {})[provider]
    if existing ~= nil and not object(existing) then
      vim.notify("yap: provider entry must be an object; settings unchanged", vim.log.levels.ERROR)
      return
    end
    local function configure(method, env)
      local entry = vim.deepcopy(existing or vim.empty_dict())
      -- These modes are mutually exclusive. Preserve endpoint/options fields.
      entry.auth = method == "ChatGPT login" and "chatgpt" or nil
      entry.api_key_env = env
      local function confirm(model)
        local preview = "Provider: "
          .. provider
          .. "\n"
          .. (env and ("Credential reference: " .. env) or "Auth: chatgpt (run yap login chatgpt separately)")
          .. "\nOther settings preserved. Replaces auth/api_key_env for this provider."
          .. "\nModel: "
          .. (model or "unchanged")
          .. "\nWrite "
          .. path
          .. "?"
        local price = model and config.model_preview(model)
        if price then
          preview = preview .. "\n" .. table.concat(price, "\n")
        end
        vim.ui.select({ "Write settings", "Cancel" }, { prompt = preview }, function(choice)
          if choice ~= "Write settings" then
            return
          end
          local current_ok, current = pcall(read, path)
          if not current_ok or current ~= original then
            vim.notify("yap: settings changed during setup; rerun :YapSetup", vim.log.levels.ERROR)
            return
          end
          settings.providers = settings.providers or vim.empty_dict()
          settings.providers[provider] = entry
          local dir = vim.fn.fnamemodify(path, ":h")
          vim.fn.mkdir(dir, "p")
          -- A private sibling file followed by rename avoids truncated settings.
          local tmp = path .. ".setup-" .. vim.fn.getpid() .. "-" .. vim.uv.hrtime()
          local fd, err = vim.uv.fs_open(tmp, "wx", 384)
          if not fd then
            vim.notify("yap: cannot write settings: " .. tostring(err), vim.log.levels.ERROR)
            return
          end
          local payload = vim.json.encode(settings) .. "\n"
          local written, write_err = vim.uv.fs_write(fd, payload, 0)
          vim.uv.fs_close(fd)
          local renamed, rename_err
          if written == #payload then
            renamed, rename_err = vim.uv.fs_rename(tmp, path)
          end
          if not renamed then
            vim.uv.fs_unlink(tmp)
            vim.notify("yap: cannot save settings: " .. tostring(write_err or rename_err), vim.log.levels.ERROR)
            return
          end
          local lines = { "Provider saved. No login, network probe or paid request was run." }
          if model then
            require("harness").config.model_groups.agent = model
            lines[#lines + 1] = "Default model set for this editor. Persist it in your existing setup:"
            lines[#lines + 1] = "model_groups = { agent = " .. string.format("%q", model) .. " }"
          end
          if method == "ChatGPT login" then
            lines[#lines + 1] = "Next: run `yap login chatgpt` in a terminal. ChatGPT login differs from API billing."
          elseif not vim.env[env] or vim.env[env] == "" then
            lines[#lines + 1] = env .. " is not set. Export it before starting Neovim; do not paste a key into Yap."
          end
          lines[#lines + 1] = "Run :checkhealth harness, then :Yap."
          lines[#lines + 1] =
            "Bash sandboxing requires bubblewrap on Linux and must not be disabled in settings. Check health before executing commands."
          lines[#lines + 1] = "The bash sandbox does not contain MCP servers or every editor action."
          vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO)
        end)
      end
      local manual = "Enter model ID manually"
      local skip = "Keep current model"
      local models = {}
      for _, combo in ipairs(config.load_models_cache() or {}) do
        if combo:sub(1, #provider + 1) == provider .. "/" then
          models[#models + 1] = combo
        end
      end
      models[#models + 1] = manual
      models[#models + 1] = skip
      vim.ui.select(models, {
        prompt = "Default model (cached catalog; no discovery request)",
        preview_item = function(combo)
          return config.model_preview(combo) or { combo, "Rate unknown" }
        end,
      }, function(model)
        if not model then
          return
        end
        if model == skip then
          confirm(nil)
        elseif model == manual then
          vim.ui.input({ prompt = "Model ID after " .. provider .. "/ (verify pricing separately): " }, function(id)
            if not id then
              return
            end
            id = vim.trim(id)
            local combo = provider .. "/" .. id
            if id == "" or id:find("%s") or not config.parse_combo(combo) then
              vim.notify("yap: invalid model ID; settings unchanged", vim.log.levels.ERROR)
              return
            end
            confirm(combo)
          end)
        else
          confirm(model)
        end
      end)
    end
    local function auth(method)
      if not method then
        return
      end
      if method == "ChatGPT login" then
        configure(method)
        return
      end
      vim.ui.input(
        {
          prompt = "Credential ENV VARIABLE NAME (not its value): ",
          default = existing and existing.api_key_env or env_names[provider],
        },
        function(env)
          if not env then
            return
          end
          env = vim.trim(env)
          if not env:match("^[A-Za-z_][A-Za-z0-9_]*$") then
            vim.notify("yap: expected an environment variable name; settings unchanged", vim.log.levels.ERROR)
            return
          end
          configure(method, env)
        end
      )
    end
    if provider == "openai" then
      vim.ui.select(
        { "API key environment variable", "ChatGPT login" },
        { prompt = "Authentication (login must be completed separately)" },
        auth
      )
    else
      auth("API key environment variable")
    end
  end)
end

return M
