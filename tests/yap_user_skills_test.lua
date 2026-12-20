local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local template = require("harness.client.template")
local system = require("harness.client.system")
local tmp = vim.fn.tempname()
local project = tmp .. "/project"
local configured = tmp .. "/configured"
local local_dir = project .. "/.agents/skills"
local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end
local function skill(path, flag)
  local lines = { "---", "description: Private description" }
  if flag then
    lines[#lines + 1] = "disable-model-invocation: " .. flag
  end
  vim.list_extend(lines, { "---", "Explicit skill body" })
  write(path, lines)
end
skill(configured .. "/manual.md", "true")
skill(local_dir .. "/private/SKILL.md", "true # user only")
write(configured .. "/private.md", { "---", "description: Shadowed description", "---", "Shadowed body" })
vim.cmd.cd(project)
yap.setup({ skills_dir = configured, templates_dir = tmp .. "/templates" })

assert(template.skills_intro_lines() == nil, "user-only skills advertised")
local about = system.about()
for _, hidden in ipairs({ "Private description", "Shadowed description", "/manual.md", "/private/SKILL.md", "Explicit skill body" }) do
  assert(not about:find(hidden, 1, true), "private skill leaked: " .. hidden)
end

local buf = yap.new()
local sends = 0
local send = yap.send
yap.send = function()
  sends = sends + 1
end
for _, name in ipairs({ "manual", "private" }) do
  yap.insert(name)
end
yap.send = send
local text = th.lines(buf)
assert(select(2, text:gsub("Explicit skill body", "")) == 2, "explicit insertion failed")
assert(not text:find("disable-model-invocation", 1, true), "frontmatter inserted")
assert(not text:find("Private description", 1, true), "description inserted")
assert(not text:find("Shadowed body", 1, true), "disabled override lost precedence")
assert(sends == 0, "skill insertion sent unexpectedly")
assert(template.skills_intro_lines() == nil, "insertion advertised private skills")

-- False, omitted, and quoted string values do not opt out; body text is not metadata.
for _, flag in ipairs({ "false", '"true"' }) do
  skill(configured .. "/manual.md", flag)
  local intro = template.skills_intro_lines()
  assert(intro and #intro == 1 and intro[1]:find("manual", 1, true), "non-boolean flag hid skill")
end
skill(configured .. "/manual.md")
assert(#template.skills_intro_lines() == 1, "missing flag hid skill")
write(configured .. "/manual.md", { "disable-model-invocation: true", "Plain body" })
assert(#template.skills_intro_lines() == 1, "body text treated as frontmatter")
skill(configured .. "/manual.md", "true")
assert(template.skills_intro_lines() == nil, "metadata changes were not refreshed")
vim.cmd.cd(th.ROOT)
vim.fn.delete(tmp, "rf")
print("OK user-invoked skills")
