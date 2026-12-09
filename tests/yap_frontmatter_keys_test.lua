local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local frontmatter = require("harness.model.frontmatter")

-- Assert the Lua frontmatter writer/parser knows the same key set as the Go
-- language-service inventory. The keys live in a shared JSON fixture so the
-- two sides cannot drift apart unnoticed.
local path = th.ROOT .. "/tests/frontmatter_keys.json"
local f = io.open(path, "r")
assert(f, "frontmatter keys fixture not found: " .. path)
local data = f:read("*a")
f:close()

local keys = vim.json.decode(data)
assert(#keys > 0, "frontmatter keys fixture is empty")

local list_keys = { tools = true }
local map_keys = { previous = true }

-- Build a frontmatter carrying every canonical key, parse it back and assert
-- each key survives, so the Lua writer cannot drift from the Go side.
local lines = { "---" }
for _, k in ipairs(keys) do
  if list_keys[k] then
    lines[#lines + 1] = k .. ":"
    lines[#lines + 1] = "- item"
  elseif map_keys[k] then
    lines[#lines + 1] = k .. ":"
    lines[#lines + 1] = "  key: value"
  elseif k == "turns" then
    lines[#lines + 1] = "turns: 3"
  else
    lines[#lines + 1] = k .. ": value"
  end
end
lines[#lines + 1] = "---"

local fm = frontmatter.parse(lines)
assert(fm, "frontmatter with all canonical keys must parse")

for _, k in ipairs(keys) do
  if k == "turns" then
    assert(fm.turns == 3, "turns not recovered: " .. vim.inspect(fm.turns))
  elseif list_keys[k] then
    local v = fm[k]
    assert(v and #v == 1 and v[1] == "item", k .. " list not recovered: " .. vim.inspect(v))
  elseif map_keys[k] then
    local v = fm[k]
    assert(v and vim.tbl_count(v) == 1 and v["key"] == "value", k .. " map not recovered: " .. vim.inspect(v))
  else
    assert(fm[k] == "value", k .. " not recovered: " .. vim.inspect(fm[k]))
  end
end

local full = frontmatter.render({
  description = "First\r\nsecond:  ",
  model = "m",
  provider = "p",
  data_dir = "/data",
  cache_dir = "/cache",
  agent = "worker",
  turns = 0,
  created_at = "created",
  updated_at = "updated",
  previous = { ["a/new"] = "2026-02-01", ["z/old"] = "2026-01-01" },
  kind = "eval",
  eval_status = "applied",
  forked_from = "/fork",
  subagent_parent = "/parent",
  tools = { "search", "read" },
  unknown = "ignored",
})
assert(
  vim.deep_equal(full, {
    "---",
    "description: First second",
    "model: m",
    "provider: p",
    "data_dir: /data",
    "cache_dir: /cache",
    "agent: worker",
    "turns: 0",
    "created_at: created",
    "updated_at: updated",
    "previous:",
    "  z/old: 2026-01-01",
    "  a/new: 2026-02-01",
    "kind: eval",
    "eval_status: applied",
    "forked_from: /fork",
    "subagent_parent: /parent",
    "tools:",
    "  - search",
    "  - read",
    "---",
  }),
  "render order or formatting changed: " .. vim.inspect(full)
)
assert(vim.deep_equal(frontmatter.parse(full).tools, { "search", "read" }))

local minimal = { "---", "model: ", "provider: ", "---" }
assert(vim.deep_equal(frontmatter.render({ model = "", provider = "" }), minimal))
assert(
  vim.deep_equal(
    frontmatter.render({
      model = "",
      provider = "",
      description = "",
      data_dir = "",
      cache_dir = "",
      previous = {},
      tools = {},
    }),
    minimal
  ),
  "empty optional values must be suppressed"
)
for _, key in ipairs({
  "agent",
  "turns",
  "created_at",
  "updated_at",
  "kind",
  "eval_status",
  "forked_from",
  "subagent_parent",
}) do
  local input = { model = "", provider = "", [key] = "" }
  assert(
    vim.deep_equal(frontmatter.render(input), {
      "---",
      "model: ",
      "provider: ",
      key .. ": ",
      "---",
    }),
    key .. " must retain an empty string"
  )
end
assert(not pcall(frontmatter.render, { provider = "p" }), "model remains required")
assert(not pcall(frontmatter.render, { model = "m" }), "provider remains required")

local tolerant = frontmatter.parse({
  "---  ",
  "model: ",
  "provider: p   ",
  "data_dir: ",
  "cache_dir: ",
  "description: raw: ",
  "turns: invalid",
  "previous:",
  "  p/m: timestamp",
  "tools: [ignored inline value]",
  "- read  ",
  "  - ",
  "  - search",
  "unknown:",
  "  - ignored",
  "  nested: ignored",
  "# ignored comment",
  "---",
})
assert(
  vim.deep_equal(tolerant, {
    model = "",
    provider = "p",
    data_dir = "",
    cache_dir = "",
    description = "raw:",
    previous = { ["p/m"] = "timestamp" },
    tools = { "read", "search" },
  }),
  "tolerant parsing changed: " .. vim.inspect(tolerant)
)
assert(frontmatter.parse({ "---", "tools:", "previous:", "---" }).tools == nil)
assert(frontmatter.parse({ "---", "model: m" }) == nil, "unterminated block must not parse")

print("OK frontmatter keys conformance")
