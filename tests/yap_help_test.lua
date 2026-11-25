local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local buf = yap.new()

local function find_map(maps, lhs, desc)
  for _, map in ipairs(maps) do
    if map.lhs == lhs and map.desc == desc then
      return true
    end
  end
end

assert(find_map(vim.api.nvim_buf_get_keymap(buf, "n"), "g?", "yap: show shortcuts"), "g? shortcut missing")
local panel, win = yap.show_keymaps(buf)
assert(vim.api.nvim_win_is_valid(win), "shortcut panel did not open")
local lines = th.lines(panel)
assert(lines:match("Yap shortcuts %(current buffer%)"), "panel heading missing")
assert(lines:match("send"), "buffer-local shortcuts missing")
assert(lines:match("sessions"), "global shortcuts missing")
assert(
  lines:find("Next message", 1, true)
    and lines:find("Fold all agent messages", 1, true)
    and lines:find("Toggle fold", 1, true),
  "fold/navigation shortcuts missing"
)
assert(lines:find("[a / ]a", 1, true), "paired prev/next keys not combined")
assert(lines:find("Previous / Next assistant message", 1, true), "paired description not combined")
assert(not lines:find("yap: z", 1, true), "native fold passthroughs leaked into help")
assert(lines:match("Search with /, n and N"), "native-search hint missing")
vim.api.nvim_win_close(win, true)
print("OK help panel")
