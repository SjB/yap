-- Display-only events persisted in the Markdown transcript.
local M = {}

function M.now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

function M.line(kind, text, fields)
  local event = vim.tbl_extend("keep", fields or {}, { type = kind, text = text, ts = M.now() })
  -- A path or other string may contain an HTML comment terminator.
  local json = vim.json.encode(event):gsub(">", "\\u003e"):gsub("<", "\\u003c")
  return "<!-- yap:event " .. json .. " -->"
end

--- One grouped `yap:event` marker for the send prelude (resumed, model, cwd,
--- cost). All four changes share the send's timestamp and one line instead of
--- scattering a marker per change. `parts` carries the structured fields; the
--- structural parser expands them back into individual events.
function M.prelude(parts, ts, text)
  local event = vim.tbl_extend("keep", parts, { type = "session_prelude", text = text, ts = ts })
  local json = vim.json.encode(event):gsub(">", "\\u003e"):gsub("<", "\\u003c")
  return "<!-- yap:event " .. json .. " -->"
end

return M
