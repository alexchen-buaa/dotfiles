-- Rex configuration: tmux muscle memory on top of Rex's built-in actions.
-- Rex "tabs" are tmux windows; "panes" are tmux panes. List the built-ins with
-- `rex -C <client> actions` and check this file with `rex config check`.
--
-- Custom actions live in modules next to this file; every binding is here.
--
-- Prefer the app's own actions: they keep the app and the server in step.
-- Changing tabs or focus from Lua on the server can leave the app showing one
-- tab while keys go to another.
local PREFIX = "ctrl+a"

local function map(key, action, args)
  rex.bind(PREFIX .. ">" .. key, action, args)
end

require("panes")

-- Pane navigation and repeatable resize
for key, direction in pairs{ h = "left", j = "down", k = "up", l = "right" } do
  rex.bind("ctrl+" .. key, "navigate", { direction = direction, key = "ctrl+" .. key })

  map(key, "resize_repeat", { direction = direction })
  map("shift+" .. key, "focus_pane", { direction = direction })
  map(direction, "focus_pane", { direction = direction })

  rex.bind("resize/" .. key, "pane.resize", { direction = direction })
  rex.bind("resize/shift+" .. key, "pane.resize", { direction = direction, amount = 15 })
end

rex.bind("resize/space", "pane.balance")
rex.bind("resize/enter", "client.mode.exit")

-- Tabs (tmux windows). Numbered from 0 by position, so closing one shifts the
-- rest down, like base-index 0 with renumber-windows on.
map("c", "client.tab.new")
map("n", "client.tab.next")
map("p", "client.tab.previous")
map(",", "client.tab.rename")
map("shift+7", "client.tab.close") -- &
for i = 0, 9 do
  map(tostring(i), "client.tab.goto", { index = i + 1 })
end

-- Sessions
map("s", "session.switch")
map("w", "session.switch") -- choose-tree
map("shift+4", "session.rename") -- $
map("shift+9", "session.previous") -- (
map("shift+0", "session.next") -- )

-- Panes
map("shift+5", "pane.split", { direction = "right" }) -- %
map("shift+'", "pane.split", { direction = "down" }) -- "
map("o", "pane.focus_next")
map("shift+[", "swap_pane", { offset = -1 }) -- {
map("shift+]", "swap_pane", { offset = 1 }) -- }
map("z", "pane.zoom")
map("x", "pane.close")
map("space", "pane.balance")
map("shift+1", "pane.move_to_new_tab") -- ! (break-pane)
map("g", "pane.new_floating") -- display-popup
map("[", "pane.copy_mode.enter")

-- Rex extras
map("shift+;", "client.palette.toggle") -- : (command prompt)
map("/", "client.find.open")
map("r", "client.config.reload")

-- ctrl+l is taken by pane navigation; prefix ctrl+l clears the screen
map("ctrl+l", "pane.send_key", { key = "ctrl+l" })

-- Press the prefix twice to send it to the terminal
map(PREFIX, "pane.send_key", { key = PREFIX })
