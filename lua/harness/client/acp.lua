local M = {}

local function profiles()
  return require("harness").config.acp_agents
end

function M.command(name)
  local command = profiles()[name]
  if type(command) ~= "table" or not vim.islist(command) or #command == 0 then
    return nil, "configure acp_agents." .. name .. " with the agent's command and arguments"
  end
  for _, arg in ipairs(command) do
    if type(arg) ~= "string" then
      return nil, "ACP command arguments must be strings"
    end
  end
  if vim.fn.executable(command[1]) ~= 1 then
    return nil, "ACP agent is not executable: " .. command[1]
  end
  return command
end

function M.open(name)
  if not name or name == "" then
    local names = vim.tbl_keys(profiles())
    table.sort(names)
    if #names == 0 then
      vim.notify("yap: configure an agent in acp_agents first", vim.log.levels.WARN)
    elseif #names == 1 then
      M.open(names[1])
    else
      vim.ui.select(names, { prompt = "Yap ACP agent" }, function(choice)
        if choice then
          M.open(choice)
        end
      end)
    end
    return
  end
  if not name:match("^[%w_.-]+$") then
    vim.notify("yap: invalid ACP profile name", vim.log.levels.WARN)
    return
  end
  local command, err = M.command(name)
  if not command then
    vim.notify("yap: " .. err, vim.log.levels.WARN)
    return
  end
  require("harness").new({ provider = "acp", model = name })
end

function M.history(buf)
  local parsed = require("harness.model.structure").parse(buf)
  local prompt = parsed.headings[#parsed.headings]
  if not prompt or prompt.role ~= "user" then
    return nil
  end
  local first = require("harness.model.frontmatter").end_line(buf) or 0
  local lines = vim.api.nvim_buf_get_lines(buf, first, prompt.line, false)
  local draft = vim.api.nvim_buf_get_lines(buf, prompt.line, -1, false)
  return vim.fn.sha256(table.concat(lines, "\n")), #parsed.headings, table.concat(draft, "\n"):find("%S") ~= nil
end

return M
