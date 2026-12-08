-- The harness's own system message: the "About Yap" boilerplate injected as
-- the first system message on every send, plus the user's agents_file rules
-- (or the configured fallback system prompt) for new sessions.

local M = {}

local template = require("harness.client.template")
local paths = require("harness.path")

-- The plugin's install root, derived from this file's location on the
-- runtimepath, so the self-help hint points at the real README/doc wherever
-- yap is installed instead of a hardcoded development path.
local yap_install_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")

local function harness()
  return require("harness")
end

--- The "About Yap" boilerplate, independent of agents_file (the user's rules)
--- and never stored in the session file. `buf` is used only for the per-send
--- session-path hint (the agent's scratch/assets location).
function M.about(buf)
  local skills = template.skills_intro_lines()
  local agents = template.agents_intro_lines()
  local about = [[# About Yap

You are running inside Yap, an agent harness for Neovim. The conversation is an editable Markdown buffer and the source of truth: `# @system`, `# @user`, and `# @assistant` headings delimit messages; editing or deleting a message branches or rewrites history, and the visible transcript is what is re-sent. Never emit one of those headings or a `<!-- yap:` marker line in a reply; indent or fence it instead.

A `@path` file reference in the transcript (e.g. `@agent/tools/sessions.go`) is relative to the project's working directory (`:pwd`), never the home directory.

Between turns, tool calls and their results are plain text in the transcript, not re-executed or re-sent. Tool results are scrubbed of secrets before they enter the transcript: a `[REDACTED]` in a tool result means `agent/safety/scrub.go` in this plugin replaced a value that matched its secret patterns (named keys, tokens, private keys) — that is expected redaction, not a bug in the tool, and not worth investigating.

When asked about Yap itself, read `README.md` / `doc/yap.txt` in the plugin (]] .. yap_install_root .. [[) rather than guessing.

For GitHub searches and reading GitHub code, repositories, issues, pull requests, files, or Projects, use the configured MCP GitHub tools (prefixed `mcp_`) rather than fetch, bash, or `gh`. Use other tools only if those cannot perform the needed operation; never pass a credential in tool arguments.

## Skills

Skills are reusable on-demand instructions in Markdown files under ]] .. harness().config.skills_dir .. [[ (`<name>.md`). Before working in a listed domain, `read` the matching skill file and follow it; read only what you need.]]
  if skills then
    about = about .. "\n\n" .. table.concat(skills, "\n")
  end
  about = about
    .. "\n\n"
    .. [[## Parallel tool calls

When you need several independent read-only results (read, search, glob, fetch, models, sessions), request them all in one message — they run concurrently. Batch your reads: opening two files at once is faster than opening them one after another.

## Subagents

Use `subagent` to delegate a self-contained subtask that is large or independent enough to benefit from an isolated context or a different model. It blocks until the child finishes and returns the child's answer and session path; inspect the child session for its full conversation. Give the child its instructions with the `system` argument — a full system prompt you write for this task — and an optional `name` for the picker label. Pass `model` as a `provider/model` combo to run the child on the model you judge appropriate. Discover combos with the `models` tool: with no filter it lists the configured providers and their model counts, and with a filter it lists matching `provider/model` combos plus their price per 1M tokens when known. Without `model` the child runs on your own combo. When the `## Agents` list is shown below, you may pass its `agent` name instead of `system` to reuse that definition. Never create or edit agent definition files unless the user explicitly asks for a saved, reusable agent.]]
  if agents then
    about = about .. "\n## Agents\n\nThe `agent` argument accepts one of:\n\n" .. table.concat(agents, "\n")
  end
  -- Other saved sessions are reachable through the `sessions` tool; point the
  -- model at it (and at the root) so it finds past conversations instead of
  -- guessing their on-disk layout.
  about = about
    .. "\n\n## Sessions\n\nOther Yap conversations are plain Markdown transcripts under `"
    .. paths.sessions_root()
    .. '`. Use the `sessions` tool to reach them instead of guessing paths: `action="list"` names saved sessions with their descriptions, cwd and model (most recent first, capped — narrow with `filter`, `since`/`until`, or `path`); `action="search"` greps every transcript; `action="read"` prints one session\'s message outline plus its prose with tool and thinking regions stripped and its `# @system` message skipped unless `include_system` is set. Outline or search first, then page a large session with `start`/`count` or `read` a narrow line range — never load a whole huge session into context.'
  -- The agent needs the session's two file locations on every send. Authored
  -- work belongs with the session; disposable inputs and build output do not.
  local spath = buf and paths.session_path(buf)
  if spath then
    local sdir = vim.fn.fnamemodify(spath, ":h")
    local adir = paths.assets_dir(buf)
    local cdir = paths.cache_dir(buf)
    about = about
      .. "\n\n## Session files\n\nThis session lives in `"
      .. sdir
      .. "`. Keep authored supporting files in `assets/` (`"
      .. adir
      .. "/`): Python/Lua repro scripts, analysis notes and data, generated reports, and images referenced in this conversation. They stay with the session and are synced. Use the session cache folder (`"
      .. cdir
      .. "`) for disposable inputs and output: fetched downloads, inspection clones, extracted archives, build trees, and transient logs. In every tool `/tmp` means `<cdir>/tmp` (bash's sandbox binds it over /tmp; read, write, edit, search and glob resolve it there), so a scratch file one tool writes is visible to the next and persists for the session. Edit project source in the project; do not put supporting scripts there just because the project is writable. Do not put authored supporting files in the cache just because they could be recreated."
  end
  return about
end

--- The system prompt for NEW sessions: the agents_file rules when present,
--- else the configured fallback.
function M.prompt()
  local f = io.open(harness().config.agents_file, "r")
  if f then
    local text = f:read("*a")
    f:close()
    text = text:gsub("%s+$", "")
    if text ~= "" then
      return text
    end
  end
  return harness().config.system
end

return M
