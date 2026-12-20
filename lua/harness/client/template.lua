local M = {}
local document = require("harness.model.document")
local util = require("harness.util")
local frontmatter = require("harness.model.frontmatter")
local HEAD = require("harness.model.structure").HEAD

local function config()
  return require("harness").config
end
local function running(buf)
  return require("harness").is_running(buf)
end

-- ─── Templates & skills ────────────────────────────────────────────────────

--- `*.md` files in `dir`, sorted by name; empty when the dir is missing.
local function list_md(dir)
  if not dir or dir == "" then
    return {}
  end
  dir = vim.fs.normalize(dir)
  local out = {}
  for name, type in vim.fs.dir(dir) do
    -- glob("*.md") skips dotfiles; vim.fs.dir does not.
    if type == "file" and name:sub(1, 1) ~= "." and name:match("%.md$") then
      local path = vim.fs.joinpath(dir, name)
      out[#out + 1] = { path = path, name = vim.fn.fnamemodify(path, ":t:r") }
    end
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

--- Skill roots in lookup order, refreshed against the current working directory.
function M.skill_dirs()
  local dirs = { vim.fs.joinpath(vim.fn.getcwd(), ".agents", "skills") }
  local dir = config().skills_dir
  if dir and dir ~= "" then
    dir = vim.fs.normalize(dir)
    if dir ~= dirs[1] then
      dirs[#dirs + 1] = dir
    end
  end
  return dirs
end

local function skill_entries()
  local entries, seen = {}, {}
  for _, dir in ipairs(M.skill_dirs()) do
    local candidates = list_md(dir)
    for name, kind in vim.fs.dir(dir) do
      if kind == "directory" and name:sub(1, 1) ~= "." then
        local path = vim.fs.joinpath(dir, name, "SKILL.md")
        local stat = vim.uv.fs_stat(path)
        if stat and stat.type == "file" then
          candidates[#candidates + 1] = { name = name, path = path }
        end
      end
    end
    for _, entry in ipairs(candidates) do
      if not seen[entry.name] then
        seen[entry.name] = true
        entries[#entries + 1] = entry
      end
    end
  end
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

--- The leading frontmatter of a skill file as its key-bearing lines and
--- the index of its first body line. An unterminated block still yields its
--- keys (with the whole file as body), so a hand-edited file keeps its intro
--- line; a file without frontmatter yields no key lines.
local function header_parts(lines)
  local block, body_start = frontmatter.split(lines)
  if block then
    return block, body_start
  end
  if frontmatter.is_fence(lines[1]) then
    return lines, 1
  end
  return {}, 1
end

--- Split optional YAML frontmatter (`---` ... `---`) off a skill file and
--- return its description, body lines and model-invocation opt-out.
local function skill_parts(text)
  local description
  local disable_model_invocation = false
  local lines = vim.split(text, "\n", { plain = true })
  local keys, body_start = header_parts(lines)
  for i = 2, #keys do
    local d = lines[i]:match("^description:%s*(.*)%s*$")
    if d then
      description = d
    end
    local disabled = keys[i]:match("^disable%-model%-invocation:%s*(.-)%s*$")
    if disabled then
      disable_model_invocation = disabled == "true" or disabled:match("^true%s+#") ~= nil
    end
  end
  return description, vim.list_slice(lines, body_start), disable_model_invocation
end

--- All insertable entries: templates first, then skills (both resolvable by
--- `insert(name)`; the picker shows templates only).
local function template_entries()
  local entries = {}
  for _, t in ipairs(list_md(config().templates_dir)) do
    entries[#entries + 1] = { label = t.name, name = t.name, path = t.path, kind = "template" }
  end
  for _, s in ipairs(skill_entries()) do
    entries[#entries + 1] = { label = s.name, name = s.name, path = s.path, kind = "skill" }
  end
  return entries
end

--- A template is treated as a native snippet when it uses LSP snippet
--- syntax (`$N` tabstops or `${...}` placeholders).
local function is_snippet(text)
  return text:find("%$[%d{]") ~= nil
end

--- Append a template as a message: a leading `# @role` heading is
--- used as-is (so a template can be a prefill or raw message); otherwise the
--- text is a `# @user` message. `document.append_message` owns the
--- reuse-the-trailing-heading-or-wrap decision.
function M.append_as_message(buf, lines)
  if #lines == 0 then
    vim.notify("yap: template is empty", vim.log.levels.WARN)
    return
  end
  local role = lines[1]:match(HEAD)
  if role then
    local body = {}
    for i = 2, #lines do
      body[#body + 1] = lines[i]
    end
    document.append_message(buf, role, body)
  else
    document.append_message(buf, "user", lines)
  end
end

--- Append `body` (a message, no surrounding blank lines) to the end
--- of the buffer as a native snippet: one blank line of separation, cursor
--- left on the first tabstop. `<Tab>`/`<S-Tab>` jump between placeholders
--- and typing over a placeholder replaces it (Neovim's snippet machinery).
function M.append_snippet(buf, body)
  local n = vim.api.nvim_buf_line_count(buf)
  -- The snippet replaces the buffer's trailing blank run with one blank line.
  local keep = math.max(1, n - util.ends_blank(vim.api.nvim_buf_get_lines(buf, 0, -1, false)))
  vim.api.nvim_buf_set_lines(buf, keep, n, false, { "" })
  vim.api.nvim_win_set_cursor(0, { keep + 1, 0 })
  vim.snippet.expand("\n" .. body)
end

--- Insert `body` as a snippet at the cursor (the raw primitive behind
--- insert(name, { at_cursor = true })); on a section heading it lands below.
function M.insert_snippet_at_cursor(buf, body)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  if vim.b[buf].yap_scratch_notes and vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]:match("^# @%a+%s*$") then
    vim.api.nvim_buf_set_lines(buf, row + 1, row + 1, false, { "" })
    vim.api.nvim_win_set_cursor(0, { row + 2, 0 })
  else
    vim.api.nvim_buf_set_lines(buf, row, row, false, { "" })
    vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
  end
  vim.snippet.expand(body .. "\n")
end

--- Merge a skill's body into the buffer's `# @system` message (or create the
--- message at the top when there is none). Returns the 1-based line of the
--- `# @system` heading so the caller can reveal the merged body.
local function merge_into_system(buf, lines)
  if #lines == 0 then
    vim.notify("yap: skill is empty", vim.log.levels.WARN)
    return nil
  end
  local blines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local sys
  for i, l in ipairs(blines) do
    if l:match("^# @system%s*$") then
      sys = i
      break
    end
  end
  if not sys then
    local top = { "# @system", "" }
    vim.list_extend(top, lines)
    top[#top + 1] = ""
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, top)
    return 1
  end
  local next_head = #blines + 1
  for i = sys + 1, #blines do
    if blines[i]:match(HEAD) then
      next_head = i
      break
    end
  end
  local body = vim.list_slice(blines, sys + 1, next_head - 1)
  local ins = {}
  if #util.trim_blank(body) > 0 then
    ins[#ins + 1] = ""
  end
  vim.list_extend(ins, lines)
  ins[#ins + 1] = ""
  vim.api.nvim_buf_set_lines(buf, next_head - 1, next_head - 1, false, ins)
  return sys
end

--- Insert `lines` at the cursor (the raw primitive); on a section heading they
--- land below.
local function insert_at_cursor(buf, lines)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  if vim.b[buf].yap_scratch_notes and vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]:match("^# @%a+%s*$") then
    row = row + 1
  end
  vim.api.nvim_buf_set_lines(buf, row, row, false, vim.deepcopy(lines))
end

--- Skills intro for new sessions: a short `## Skills` list (name + frontmatter
--- description) in the system message — discoverability, not auto-load.
--- Returns nil when there are no skills.
function M.skills_intro_lines()
  local lines = {}
  for _, s in ipairs(skill_entries()) do
    local text = read_file(s.path)
    if text then
      local description, _, disabled = skill_parts(text)
      if not disabled then
        lines[#lines + 1] = "- " .. s.name .. (description and (": " .. description) or "") .. " (`" .. s.path .. "`)"
      end
    end
  end
  return #lines > 0 and lines or nil
end

--- insert(name, { at_cursor = true }).
--- `opts.at_cursor` (default false) inserts verbatim above the cursor;
--- otherwise a template appends as a message and immediately sends it,
--- while a skill merges into the system message. Snippets and at-cursor
--- inserts remain editable. While the agent is mid-turn a template or skill
--- steers the running turn (injected at the next tool boundary) instead of
--- inserting; at-cursor inserts still refuse. With no name, pick from the
--- templates (use pick_skill() for the skills-only picker).
function M.insert(name, opts, picker_kind)
  opts = opts or {}
  local buf = vim.api.nvim_get_current_buf()
  if not (vim.b[buf].yap or (vim.b[buf].yap_scratch_notes and opts.at_cursor)) then
    vim.notify("yap: not a yap buffer", vim.log.levels.WARN)
    return
  end

  local function apply(entry)
    local text = read_file(entry.path)
    if not text then
      vim.notify("yap: cannot read " .. entry.path, vim.log.levels.ERROR)
      return
    end
    local lines
    if entry.kind == "skill" then
      _, lines = skill_parts(text)
    else
      lines = vim.split(text, "\n", { plain = true })
    end
    lines = util.trim_blank(lines)
    if running(buf) then
      -- Mid-turn a template or skill steers the running turn instead of
      -- editing the streaming buffer; raw cursor inserts still refuse.
      if opts.at_cursor then
        vim.notify("yap: turn running; stop it before editing the buffer", vim.log.levels.WARN)
        return
      end
      -- Steering is always a `# @user` injection, so a leading role
      -- heading is stripped and the body is the steering text.
      if lines[1] and lines[1]:match(HEAD) then
        local body = {}
        for i = 2, #lines do
          body[#body + 1] = lines[i]
        end
        lines = util.trim_blank(body)
      end
      require("harness").steer(buf, table.concat(lines, "\n"))
      return
    end
    if entry.kind ~= "skill" and is_snippet(table.concat(lines, "\n")) then
      -- Native snippet: expand placeholders/tabstops instead of plain text.
      local body = table.concat(lines, "\n")
      if opts.at_cursor then
        M.insert_snippet_at_cursor(buf, body)
      else
        -- Same reuse decision as append_message: an unheaded snippet fills
        -- the trailing `# @user` message instead of adding a second heading.
        if not lines[1]:match(HEAD) and document.trailing_role(buf) ~= "user" then
          body = "# @user\n\n" .. body
        end
        M.append_snippet(buf, body)
      end
    elseif opts.at_cursor then
      insert_at_cursor(buf, lines)
    elseif entry.kind == "skill" then
      local sys = merge_into_system(buf, lines)
      if sys then
        -- The system block is folded closed in the default views, so reveal
        -- the merged body: otherwise a skill inject looks like a no-op.
        require("harness.ui.fold").open(sys)
        vim.notify("yap: merged skill '" .. entry.name .. "' into # @system", vim.log.levels.INFO)
      end
    else
      M.append_as_message(buf, lines)
      if #lines > 0 then
        require("harness").send(buf)
      end
    end
  end

  local entries = template_entries()
  if name then
    for _, e in ipairs(entries) do
      if e.name == name then
        apply(e)
        return
      end
    end
    vim.notify("yap: no template/skill named: " .. name, vim.log.levels.WARN)
    return
  end
  picker_kind = picker_kind or "template"
  local picker = {}
  for _, e in ipairs(entries) do
    if e.kind == picker_kind then
      picker[#picker + 1] = e
    end
  end
  if #picker == 0 then
    local dirs = picker_kind == "skill" and table.concat(M.skill_dirs(), " and ") or config().templates_dir
    vim.notify("yap: no " .. picker_kind .. "s in " .. dirs, vim.log.levels.INFO)
    return
  end
  local items = {}
  for _, e in ipairs(picker) do
    items[#items + 1] = e.label
  end
  local prompt = picker_kind == "skill" and "yap skill" or "yap insert"
  vim.ui.select(items, { prompt = prompt }, function(choice)
    if not choice then
      return
    end
    for _, e in ipairs(picker) do
      if e.label == choice then
        apply(e)
        return
      end
    end
  end)
end

--- Pick any discovered skill, including those hidden from automatic context.
function M.pick_skill(opts)
  return M.insert(nil, opts, "skill")
end

return M
