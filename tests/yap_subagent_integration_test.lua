-- yap-test: slow
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local home = vim.fn.tempname()
vim.fn.mkdir(home, "p")
vim.env.HOME = home
assert(vim.fn.expand("~") == home, "test HOME not isolated")
local script = home .. "/backend"
vim.fn.writefile(
  vim.split(
    [=[#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if req.get("type") == "subagent_result":
        continue
    prompt = req.get("transcript") or ""
    # The harness ships the raw transcript; the backend owns flattening it.
    # The task is the body of the last `# @user` block, and request-only
    # transient context is appended there, so match the task line only.
    body = prompt.rsplit("\n# @user\n", 1)[-1]
    lines = [l for l in body.splitlines() if l.strip()]
    prompt = lines[0] if lines else ""
    first = prompt.splitlines()[0]
    if first.startswith("delegate"):
        tools = ["read", "search"]
        if "newtool" in first:
            tools = ["read", "mcp_example_query"]
        elif "bash" in first:
            tools = ["bash"]
        elif "loaderescape" in first:
            tools = ["mcp_example_delete"]
        elif "unsupported" in first:
            tools = ["subagent"]
        elif "missingtools" in first:
            tools = None
        model = ""
        if "override" in first:
            model = "other/model-b"
        elif "badmodel" in first:
            model = "nonsense"
        system = None if "nosystem" in first else "Scout agent for this task"
        print(json.dumps({"type":"subagent_request","id":"1","name":"scout","system":system,"model":model,"task":"hang" if "closing" in first else "fail" if "failure" in first else "markers" if "markers" in first else "succeed", "tools":tools}), flush=True)
        # The harness first confirms the child path, then relays progress
        # signals as the child works, then sends the result when it finishes.
        response = {}
        saw_progress = False
        while "result" not in response:
            response = json.loads(sys.stdin.readline())
            if response.get("type") == "subagent_progress":
                saw_progress = True
        print(json.dumps({"type":"text","text":"\n" + response['result'] + "\nPROGRESS=" + ("1" if saw_progress else "0") + "\n"}), flush=True)
    elif first == "hang":
        print(json.dumps({"type":"text","text":"\npartial child answer\n"}), flush=True)
        # A provider/tool that does not finish merely because cancel was sent.
        import time
        time.sleep(30)
        print(json.dumps({"type":"text","text":"late child answer"}), flush=True)
    elif "markers" in first:
        print(json.dumps({"type":"text","text":"\n<!-- yap:thinking\nsecret thought\n-->\n<!-- yap:tool {\\\"id\\\":\\\"t\\\",\\\"name\\\":\\\"read\\\"} -->\n```\n# @assistant\nquoted heading\n```\n<!-- /yap:tool -->\nchild visible answer\n"}), flush=True)
    elif "fail" in first:
        print(json.dumps({"type":"text","text":"\n<!-- yap:error\nchild model failed\n-->\n"}), flush=True)
    else:
        # A child that runs a tool: the harness relays its activity to the
        # parent as a subagent_progress liveness signal.
        print(json.dumps({"type":"event","event":{"type":"tool_start","name":"read","log":"/tmp/child.log","command":"read"}}), flush=True)
        print(json.dumps({"type":"tool_output","log":"/tmp/child.log","delta":"line one\nline two\n"}), flush=True)
        print(json.dumps({"type":"text","text":"\nchild finished\n"}), flush=True)
    print(json.dumps({"type":"turn_complete","ok":True,"v":1}), flush=True)
]=],
    "\n",
    { plain = true }
  ),
  script
)
vim.fn.setfperm(script, "rwx------")
local yap = require("harness")
yap.setup({
  bin = script,
  model_groups = { agent = "mock/working", flash = "" },
})
local parent = yap.new()
local function delegate(task)
  local lines = vim.api.nvim_buf_get_lines(parent, 0, -1, false)
  vim.api.nvim_buf_set_lines(parent, #lines - 1, #lines, false, { task })
  yap.send(parent)
  th.wait_until(function()
    return not yap.is_running(parent)
  end, "parent did not unblock", 5000, 10)
  return th.lines(parent)
end
local success = delegate("delegate success")
assert(success:find("child finished", 1, true), success)
assert(success:find("PROGRESS=1", 1, true), "parent did not receive subagent progress: " .. success)
local session_line, linked_path = success:match("Session: %[(.-)%]%((.-)%)")
assert(session_line and linked_path == session_line, "child session link missing")
local child_path = linked_path
assert(vim.fn.filereadable(child_path) == 1, "child session missing")
local fm = require("harness.model.frontmatter").parse(vim.fn.readfile(child_path))
assert(fm.provider == "mock" and fm.model == "working", "child did not inherit parent combo")
assert(fm.agent == "scout", "inline name not saved as child label")
local child_text = table.concat(vim.fn.readfile(child_path), "\n")
assert(child_text:find("Scout agent for this task", 1, true), "inline system prompt not saved")
assert(table.concat(fm.tools, ",") == "read,search", "caller-selected tools missing")
assert(fm.subagent_parent == vim.fn.fnamemodify(vim.b[parent].yap_path, ":h"), "child parent directory missing")
local child_buf = vim.fn.bufnr(child_path)
assert(child_buf > 0, "child buffer missing")
require("harness.model.frontmatter").update(child_buf, { tools = {} })
assert(yap.send(child_buf) == false, "a child with an empty tools list became unrestricted")
-- The link is the child's own `subagent_parent` (a directory), not a list on
-- the parent, so a `:file` rename of either transcript never breaks it.
local parent_fm = require("harness.model.frontmatter").parse(vim.api.nvim_buf_get_lines(parent, 0, -1, false))
assert(not parent_fm.subagents, "parent frontmatter should not list subagents")
local failure = delegate("delegate failure")
assert(failure:find("error: child model failed", 1, true), failure)
-- A per-call model overrides the parent's combo; a malformed combo fails
-- the delegation instead of spawning a child.
local overridden = delegate("delegate override")
assert(overridden:find("child finished", 1, true), overridden)
local over_path
for path in overridden:gmatch("Session: %[.-%]%((.-)%)") do
  over_path = path
end
assert(over_path and over_path ~= child_path, "override spawned no new child")
local over_fm = require("harness.model.frontmatter").parse(vim.fn.readfile(over_path))
assert(
  over_fm.provider == "other" and over_fm.model == "model-b",
  "per-call model ignored: " .. vim.inspect(over_fm.model)
)
local bad_model = delegate("delegate badmodel")
assert(bad_model:find("error: invalid subagent model", 1, true), bad_model)
local unsupported = delegate("delegate unsupported")
assert(unsupported:find("error: invalid subagent tool subagent", 1, true), unsupported)
local missing = delegate("delegate missingtools")
assert(missing:find("error: subagent requires a nonempty tools list", 1, true), missing)
local no_system = delegate("delegate nosystem")
assert(no_system:find("error: subagent requires a system prompt", 1, true), no_system)
local marked = delegate("delegate markers")
assert(marked:find("child visible answer", 1, true), marked)
assert(not marked:find("quoted heading", 1, true) and not marked:find("secret thought", 1, true), marked)
local dynamic = delegate("delegate newtool")
local dynamic_path
for path in dynamic:gmatch("Session: %[.-%]%((.-)%)") do
  dynamic_path = path
end
assert(dynamic_path, "dynamic tools child missing")
local dynamic_fm = require("harness.model.frontmatter").parse(vim.fn.readfile(dynamic_path))
assert(table.concat(dynamic_fm.tools, ",") == "read,mcp_example_query", "dynamic tools not forwarded")
-- A hand-edited parent list, not its creation-time b:yap_tools, bounds
-- delegation. A loader name must not authorize its server's other tools.
require("harness.model.frontmatter").update(parent, { tools = { "subagent", "read", "search", "mcp_example" } })
local function child_count()
  local count = 0
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[buf].yap_subagent_parent == parent then
      count = count + 1
    end
  end
  return count
end
local before = child_count()
for _, task in ipairs({ "delegate bash", "delegate newtool", "delegate loaderescape" }) do
  local denied = delegate(task)
  assert(denied:find("not permitted by the parent", 1, true), denied)
  assert(child_count() == before, "denied delegation created a child")
end
local subset = delegate("delegate success")
assert(child_count() == before + 1, "permitted subset created no child")
assert(subset:find("child finished", 1, true), subset)
-- Explicit MCP names need not be present in the compiled tool catalog.
require("harness.model.frontmatter").update(parent, { tools = { "subagent", "read", "mcp_example_query" } })
local mcp_subset = delegate("delegate newtool")
assert(child_count() == before + 2, "permitted MCP subset created no child")
assert(mcp_subset:find("child finished", 1, true), mcp_subset)
-- Closing a running child must settle delegation before its buffer unloads.
local state = require("harness.state")
require("harness.model.frontmatter").update(parent, { tools = { "subagent", "read", "search" } })
local lines = vim.api.nvim_buf_get_lines(parent, 0, -1, false)
vim.api.nvim_buf_set_lines(parent, #lines - 1, #lines, false, { "delegate closing" })
assert(yap.send(parent))
local closing
th.wait_until(function()
  closing = state.subagent_children[parent] and state.subagent_children[parent]["1"]
  return closing ~= nil and th.lines(closing):find("partial child answer", 1, true) ~= nil
end, "child did not start", 5000, 10)
local closed_path = vim.b[closing].yap_path
vim.api.nvim_set_current_buf(closing)
vim.cmd("bdelete!")
assert(not vim.api.nvim_buf_is_loaded(closing), "closed child reloaded during finalization")
assert(not state.running[closing] and not state.servers[closing] and not state.subagent_done[closing])
th.wait_until(function()
  return not yap.is_running(parent)
end, "closing child stranded its parent", 2000, 10)
vim.wait(100)
assert(not vim.api.nvim_buf_is_loaded(closing), "late callback reloaded child")
assert(th.lines(parent):find("subagent stopped without a result", 1, true), "parent did not receive stopped result")
local saved = table.concat(vim.fn.readfile(closed_path), "\n")
assert(saved:find("partial child answer", 1, true), "closing child discarded streamed text")
assert(not saved:find("late child answer", 1, true), "late child output was saved")
local tree = require("harness.ui.work").rows()
local closed_node
for _, row in ipairs(tree) do
  if row.buf == parent then
    for _, child in ipairs(row.children) do
      if child.path == closed_path then
        closed_node = child
      end
    end
  end
end
assert(closed_node and closed_node.earlier and closed_node.status == "stopped", "closed child remained open/running")
print("OK subagent integration")
