local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local system = require("harness.client.system")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local function w(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local repo = tmp .. "/repo"
local outside = tmp .. "/AGENTS.md"
local root = repo .. "/AGENTS.md"
local sub = repo .. "/sub/AGENTS.md"
local override = repo .. "/override/AGENTS.override.md"
local ignored = repo .. "/override/AGENTS.md"
local claude = repo .. "/claude/CLAUDE.md"
local upper = repo .. "/upper/AGENTS.MD"
local both_agents = repo .. "/both/AGENTS.md"
local both_claude = repo .. "/both/CLAUDE.md"
local dir_named = repo .. "/dir-named/AGENTS.md"
local dir_fallback = repo .. "/dir-named/CLAUDE.md"
local nogit_parent = tmp .. "/nogit/AGENTS.md"
local nogit_child = tmp .. "/nogit/nested/AGENTS.md"
local global = tmp .. "/global.md"
local same = repo .. "/same/AGENTS.md"

w(outside, "FROM-OUTSIDE\n")
w(root, "FROM-ROOT\n")
w(sub, "FROM-SUB\n")
w(override, "USE-OVERRIDE\n")
w(ignored, "DO-NOT-USE\n")
w(claude, "USE-CLAUDE\n")
w(upper, "USE-UPPER\n")
w(both_agents, "ONLY-AGENTS\n")
w(both_claude, "NOT-CLAUDE\n")
vim.fn.mkdir(dir_named, "p")
w(dir_fallback, "AFTER-DIRECTORY\n")
w(nogit_parent, "NOGIT-PARENT\n")
w(nogit_child, "NOGIT-CHILD\n")
w(global, "GLOBAL-AGENTS-MARKER\n")
w(same, "SAME-AS-AGENTS-FILE\n")
vim.fn.mkdir(repo .. "/.git", "p")
vim.fn.mkdir(tmp .. "/skills", "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.mkdir(tmp .. "/sessions", "p")

yap.setup({
  bin = th.BIN,
  agents_file = global,
  skills_dir = tmp .. "/skills",
  templates_dir = tmp .. "/templates",
  sessions_dir = tmp .. "/sessions",
})

local function about_for(dir)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].yap_project_cwd = dir
  return system.about(buf), buf
end

local function has(text, needle)
  return text:find(needle, 1, true) ~= nil
end

local nested = repo .. "/sub/deep"
vim.fn.mkdir(nested, "p")
local about = about_for(nested)
local root_at = about:find("FROM-ROOT", 1, true)
local sub_at = about:find("FROM-SUB", 1, true)
assert(root_at and sub_at and root_at < sub_at, "ancestor order wrong:\n" .. about)
assert(not has(about, "FROM-OUTSIDE"), "walked above the git toplevel:\n" .. about)
assert(not has(about, "GLOBAL-AGENTS-MARKER"), "agents_file leaked into the prefix:\n" .. about)
assert(has(about, 'path="' .. vim.fs.normalize(root) .. '"'), "root path missing:\n" .. about)

vim.cmd.cd(nested)
local session = yap.new()
local stored = th.lines(session)
assert(has(stored, "GLOBAL-AGENTS-MARKER"), "agents_file was not the stored system prompt:\n" .. stored)
assert(not has(stored, "FROM-ROOT"), "project context was written into the session:\n" .. stored)
local sent = system.about(session)
assert(has(sent, "FROM-ROOT") and has(sent, "FROM-SUB"), "session project cwd was not used:\n" .. sent)

about = about_for(repo .. "/override")
assert(has(about, "USE-OVERRIDE"), "override file missing:\n" .. about)
assert(not has(about, "DO-NOT-USE"), "later candidate was also loaded:\n" .. about)

about = about_for(repo .. "/claude")
assert(has(about, "USE-CLAUDE"), "CLAUDE.md fallback missing:\n" .. about)

about = about_for(repo .. "/upper")
assert(has(about, "USE-UPPER"), "AGENTS.MD fallback missing:\n" .. about)

about = about_for(repo .. "/both")
assert(has(about, "ONLY-AGENTS") and not has(about, "NOT-CLAUDE"), "same-directory fallback loaded:\n" .. about)

about = about_for(repo .. "/dir-named")
assert(has(about, "AFTER-DIRECTORY"), "directory named AGENTS.md blocked the fallback:\n" .. about)

about = about_for(tmp .. "/nogit/nested")
assert(has(about, "NOGIT-CHILD") and not has(about, "NOGIT-PARENT"), "non-git walk left the start directory:\n" .. about)

yap.setup({
  bin = th.BIN,
  agents_file = same,
  skills_dir = tmp .. "/skills",
  templates_dir = tmp .. "/templates",
  sessions_dir = tmp .. "/sessions",
})
about = about_for(repo .. "/same")
assert(not has(about, "SAME-AS-AGENTS-FILE"), "agents_file was injected again:\n" .. about)
assert(has(about, "FROM-ROOT"), "skipping agents_file dropped ancestors:\n" .. about)

print("OK project context")
