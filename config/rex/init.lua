-- Rex configuration: tmux muscle memory on top of Rex's built-in actions.
-- Rex "tabs" are tmux windows; "panes" are tmux panes. List the built-ins with
-- `rex -C <client> actions` and check this file with `rex config check`.
--
-- Prefer the app's own actions: they keep the app and the server in step.
-- Changing tabs or focus from Lua on the server can leave the app showing one
-- tab while keys go to another.
local PREFIX = "ctrl+a"
local TERMINAL = "com.superlogical.terminal"

local function map(key, action, args)
  rex.bind(PREFIX .. ">" .. key, action, args)
end

local function must(result, err)
  if err ~= nil then
    error(err, 0)
  end
  return result
end

local function foreground(ctx)
  if not ctx.block_id then
    return nil
  end
  local process = rex.block.call(TERMINAL, "process", { block_id = ctx.block_id })
  return process and process.foreground
end

-- Same test as vim-tmux-navigator's is_vim, plus emacs
local function is_editor(fg)
  local name = fg and fg.name and fg.name:lower():gsub("diff$", "")
  if not name then
    return false
  end
  return name:match("^g?view$") or name:match("^g?n?vim?x?$") or name:find("emacs", 1, true)
end

-- Tiled panes of a layout tree, in order (left-to-right, top-to-bottom)
local function collect_panes(node, out)
  if node.block_id then
    table.insert(out, node.block_id)
  elseif node.split then
    collect_panes(node.split.before, out)
    collect_panes(node.split.after, out)
  end
  return out
end

-- Smart pane switching (vim-tmux-navigator): editors get the key and move
-- between their own splits; anything else moves between Rex panes. The nvim
-- side, handing off at the edge with `rex focus`, is in
-- config/nvim/lua/plugins/navigation.lua.
rex.action{
  name = "navigate",
  title = "Navigate Pane (vim-aware)",
  args = { direction = "string", key = "string" },
  run = function(ctx, args)
    if is_editor(foreground(ctx)) then
      rex.client.queue("pane.send_key", { key = args.key })
    else
      rex.client.queue("pane.focus", { direction = args.direction })
    end
  end,
}

-- tmux swap-pane -U / -D: trade places with the previous / next pane in layout
-- order, wrapping. (pane.move goes by direction instead, which does nothing
-- when no pane lies that way.)
rex.action{
  name = "swap_pane",
  title = "Swap Pane with Previous/Next",
  args = { offset = "integer" },
  run = function(ctx, args)
    local view = must(rex.session.view{})
    for _, window in ipairs(view.windows) do
      if window.window_id == view.active_window_id then
        local panes = {}
        for _, layer in ipairs(window.layers) do
          if layer.kind == "tiled" then
            collect_panes(layer.layout, panes)
          end
        end
        for i, block_id in ipairs(panes) do
          if block_id == ctx.block_id and #panes > 1 then
            local other = panes[(i - 1 + args.offset) % #panes + 1]
            must(rex.session.swap_blocks{ block_id = block_id, other_block_id = other })
            return
          end
        end
      end
    end
  end,
}

-- tmux display-popup: a centred floating shell in the current directory
rex.action{
  name = "popup",
  title = "Popup Shell",
  keywords = "float scratch layer",
  run = function(ctx)
    local fg = foreground(ctx)
    return must(rex.session.new_layer{
      bounds = { 0.2, 0.2, 0.6, 0.6 },
      focus = true,
      layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell",
        options = { cwd = fg and fg.cwd },
      },
    })
  end,
}

-- tmux `bind -r` resize: the first press resizes, then plain hjkl keep going
-- until Escape or Enter. (pane.resize alone only repeats while held.)
rex.mode("resize", { exclusive = true })

rex.action{
  name = "resize_repeat",
  title = "Resize Pane (repeatable)",
  args = { direction = "string" },
  run = function(_, args)
    rex.client.queue("pane.resize", { direction = args.direction })
    rex.client.queue("client.mode.enter", { name = "resize" })
  end,
}

for key, direction in pairs{ h = "left", j = "down", k = "up", l = "right" } do
  rex.bind("ctrl+" .. key, "navigate", { direction = direction, key = "ctrl+" .. key })

  map(key, "resize_repeat", { direction = direction })
  map("shift+" .. key, "pane.focus", { direction = direction })
  map(direction, "pane.focus", { direction = direction })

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
map("g", "popup")

-- Rex extras
map("shift+;", "client.palette.toggle") -- : (command prompt)
map("/", "client.find.open")
map("r", "client.config.reload")

-- ctrl+l is taken by pane navigation; prefix ctrl+l clears the screen
map("ctrl+l", "pane.send_key", { key = "ctrl+l" })

-- Press the prefix twice to send it to the terminal
map(PREFIX, "pane.send_key", { key = PREFIX })
