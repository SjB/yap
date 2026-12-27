local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local template = require("harness.client.template")
local system = require("harness.client.system")
local tmp = vim.fn.tempname()
local project = tmp .. "/project"
local local_dir = project .. "/.agents/skills"
local global_dir = tmp .. "/configured"

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end
local function skill(path, description, body)
  write(path, { "---", "description: " .. description, "---", body })
end

skill(global_dir .. "/global.md", "Configured skill", "Global body")
skill(global_dir .. "/shared.md", "Global shared", "Wrong shared body")
skill(global_dir .. "/packaged/SKILL.md", "Configured package", "Packaged body")
skill(local_dir .. "/local.md", "Local skill", "Local body")
skill(local_dir .. "/shared/SKILL.md", "Project shared", "Project shared body")
skill(local_dir .. "/dual.md", "Flat wins", "Flat body")
skill(local_dir .. "/dual/SKILL.md", "Directory loses", "Wrong directory body")
skill(local_dir .. "/.hidden.md", "Hidden", "Hidden body")
write(local_dir .. "/not-a-skill/notes.md", { "Not a skill" })
write(tmp .. "/templates/shared.md", { "Template body" })
vim.fn.mkdir(tmp .. "/other", "p")
vim.cmd.cd(project)
yap.setup({ skills_dir = global_dir, templates_dir = tmp .. "/templates" })

local expected = {
  "- dual: Flat wins (`" .. local_dir .. "/dual.md`)",
  "- global: Configured skill (`" .. global_dir .. "/global.md`)",
  "- local: Local skill (`" .. local_dir .. "/local.md`)",
  "- packaged: Configured package (`" .. global_dir .. "/packaged/SKILL.md`)",
  "- shared: Project shared (`" .. local_dir .. "/shared/SKILL.md`)",
}
assert(vim.deep_equal(template.skills_intro_lines(), expected), vim.inspect(template.skills_intro_lines()))
local about = system.about()
for _, line in ipairs(expected) do
  assert(about:find(line, 1, true), "skill absent from About Yap: " .. line)
end
assert(not about:find("Local body", 1, true), "skill body auto-loaded")

local buf = yap.new()
for _, name in ipairs({ "local", "global", "packaged", "dual" }) do
  yap.insert(name)
end
local text = th.lines(buf)
for _, body in ipairs({ "Local body", "Global body", "Packaged body", "Flat body" }) do
  assert(text:find(body, 1, true), "missing inserted body: " .. body)
end
assert(not text:find("description:", 1, true), "frontmatter inserted")
local send = yap.send
yap.send = function() end
yap.insert("shared")
yap.send = send
assert(th.lines(buf):find("Template body", 1, true), "template should retain name precedence")
vim.fn.delete(tmp .. "/templates/shared.md")
yap.insert("shared")
assert(th.lines(buf):find("Project shared body", 1, true), "project skill did not override configured skill")
assert(not th.lines(buf):find("Wrong", 1, true), "overridden skill inserted")

-- Discovery follows :cd and reads new files without setup() being called again.
vim.cmd.cd(tmp .. "/other")
local elsewhere = table.concat(template.skills_intro_lines(), "\n")
assert(not elsewhere:find(local_dir, 1, true), "old project skills leaked after :cd")
assert(elsewhere:find("Global shared", 1, true), "configured skill lost after :cd")
skill(tmp .. "/other/.agents/skills/new/SKILL.md", "New project", "New body")
assert(system.about():find("New project", 1, true), "new skill not refreshed")
vim.fn.delete(global_dir, "rf")
assert(#template.skills_intro_lines() == 1, "missing configured directory hid project skill")
vim.fn.delete(tmp .. "/other/.agents", "rf")
assert(template.skills_intro_lines() == nil, "missing directories should yield no skills")
vim.cmd.cd(th.ROOT)
vim.fn.delete(tmp, "rf")
print("OK project-local skills")
