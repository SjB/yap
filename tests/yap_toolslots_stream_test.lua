-- yap-test: slow
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local script = vim.fn.tempname()
vim.fn.writefile(
  vim.split(
    [=[#!/usr/bin/env python3
import json, sys

def emit(kind, **fields):
    print(json.dumps(dict(type=kind, **fields)), flush=True)

def release():
    assert json.loads(sys.stdin.readline())["type"] == "release"

for line in sys.stdin:
    req = json.loads(line)
    if req.get("type") != "turn":
        continue
    emit("text", text="\nDelegating now.\n\n")
    for i in ["a", "b"]:
        header = {"id":"same", "name":"subagent", "arguments":{"system":"Scout", "task":"Investigate " + i, "tools":["read"]}}
        emit("tool_slot", slot=i, text="<!-- yap:tool " + json.dumps(header) + " -->\n<!-- /yap:tool -->\n\n")
    emit("tool_slot_state", slot="a", state="running")
    release()
    emit("tool_slot_result", slot="b", text="B done\n")
    release()
    if "cancel" in req.get("transcript", ""):
        emit("turn_complete", ok=False, cancelled=True, v=1)
    else:
        emit("tool_slot_result", slot="a", text="A done\n")
        emit("text", text="Finished.\n")
        emit("turn_complete", ok=True, v=1)
]=],
    "\n",
    { plain = true }
  ),
  script
)
vim.fn.setfperm(script, "rwx------")
local yap = th.boot({ bin = script, model_groups = th.MOCK })
local state = require("harness.state")
local slots = require("harness.client.toolslots")
local function release(buf)
  state.servers[buf]:write('{"type":"release"}\n')
end
local function run(cancel)
  local buf = yap.new()
  local n = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_buf_set_lines(buf, n - 1, n, false, { cancel and "cancel pending" or "delegate work" })
  yap.send(buf)
  th.wait_until(function()
    return th.lines(buf):find("Investigate b", 1, true) ~= nil
  end, "delegations not visible while blocked")
  local text = th.lines(buf)
  assert(text:find("Delegating now.", 1, true) < text:find("Investigate a", 1, true), text)
  assert(not text:find("done", 1, true), text)
  local regions = require("harness.model.structure").parse(buf).regions
  local tools = vim.tbl_filter(function(r)
    return r.kind == "tool"
  end, regions)
  assert(#tools == 2, vim.inspect(regions))
  assert(slots.status(buf, tools[1].start) == "running")
  assert(slots.status(buf, tools[2].start) == "queued")
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "Edited above" })
  release(buf)
  th.wait_until(function()
    return th.lines(buf):find("B done", 1, true) ~= nil
  end, "B result blocked on A")
  assert(yap.is_running(buf) and not th.lines(buf):find("A done", 1, true))
  release(buf)
  th.wait_until(function()
    return not yap.is_running(buf)
  end, "turn did not finish")
  text = th.lines(buf)
  if cancel then
    assert(text:find("Tool cancelled before a result was received.", 1, true), text)
    assert(text:find("B done", 1, true), text)
  else
    assert(text:find("A done", 1, true) < text:find("Investigate b", 1, true), text)
    assert(text:find("B done", 1, true) < text:find("Finished.", 1, true), text)
  end
  assert(#vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("yap_tool_slots"), 0, -1, {}) == 0)
end
run(false)
run(true)
print("OK tool slots stream")
