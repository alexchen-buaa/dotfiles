-- Pane actions: vim-aware navigation, tmux-style focus and swap, repeatable
-- resize. Bindings are in init.lua.
local utils = require("utils")
local must, foreground, tiled_panes = utils.must, utils.foreground, utils.tiled_panes

-- Same test as vim-tmux-navigator's is_vim, plus emacs
local function is_editor(fg)
  local name = fg and fg.name and fg.name:lower():gsub("diff$", "")
  if not name then
    return false
  end
  return name:match("^g?view$") or name:match("^g?n?vim?x?$") or name:find("emacs", 1, true)
end

-- Whether rect b shares the edge of rect a that faces direction
local EDGES = { left = { 1, -1 }, right = { 1, 1 }, up = { 2, -1 }, down = { 2, 1 } }
local EPS = 1e-6

local function borders(a, b, direction)
  local axis, sign = EDGES[direction][1], EDGES[direction][2]
  local o = 3 - axis
  local a_edge = sign > 0 and a[axis] + a[axis + 2] or a[axis]
  local b_edge = sign > 0 and b[axis] or b[axis] + b[axis + 2]
  return math.abs(a_edge - b_edge) < EPS
    and b[o] < a[o] + a[o + 2] - EPS and a[o] < b[o] + b[o + 2] - EPS
end

-- tmux-style directional focus: when several panes border the current one,
-- go to the one most recently left (right, left, right returns to the same
-- right pane). Otherwise use the app's own pane.focus. Editors at their edge
-- call this too (`rex do focus_pane`), so the strategy lives here alone.
local last_left, tick = {}, 0

-- The panes across rect's edge facing direction: the one most recently left,
-- and how many there are
local function across(panes, rect, direction, skip)
  local best, best_tick, count = nil, 0, 0
  for _, pane in ipairs(panes) do
    if pane.block_id ~= skip and borders(rect, pane.rect, direction) then
      count = count + 1
      local t = last_left[pane.block_id] or 0
      if t > best_tick then
        best, best_tick = pane.block_id, t
      end
    end
  end
  return best, count
end

local function focus_pane(ctx, direction)
  local panes, from = tiled_panes(), nil
  for _, pane in ipairs(panes) do
    if pane.block_id == ctx.block_id then
      from = pane.rect
    end
  end
  if ctx.block_id then
    tick = tick + 1
    last_left[ctx.block_id] = tick
  end
  if from then
    local best, count = across(panes, from, direction, ctx.block_id)
    if count == 0 then
      -- Wrap like tmux, to the far edge in line with this pane, or stay put:
      -- the app's wrap falls back to the next pane in layout order, so ctrl+j
      -- in a full-height left pane went right
      local axis, sign = EDGES[direction][1], EDGES[direction][2]
      local far = { from[1], from[2], from[3], from[4] }
      far[axis] = far[axis] - sign
      best, count = across(panes, far, direction, ctx.block_id)
      if count == 0 then
        return
      end
    end
    if count > 1 and best then
      return must(rex.session.focus_block{ block_id = best })
    end
  end
  if ctx.origin == "api" then -- `rex do`: the app only takes its own keys
    must(rex.session.focus_direction{ direction = direction, wrap = true })
  else
    rex.client.queue("pane.focus", { direction = direction, wrap = true })
  end
end

rex.action{
  name = "focus_pane",
  title = "Focus Pane (remember last)",
  args = { direction = "string" },
  run = function(ctx, args)
    focus_pane(ctx, args.direction)
  end,
}

-- Smart pane switching (vim-tmux-navigator): editors get the key and move
-- between their own splits; anything else moves between Rex panes. The nvim
-- side, handing off at the edge with `rex do focus_pane`, is in
-- config/nvim/lua/plugins/navigation.lua.
rex.action{
  name = "navigate",
  title = "Navigate Pane (vim-aware)",
  args = { direction = "string", key = "string" },
  run = function(ctx, args)
    if is_editor(foreground(ctx)) then
      rex.client.queue("pane.send_key", { key = args.key })
    else
      focus_pane(ctx, args.direction)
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
    local panes = tiled_panes()
    for i, pane in ipairs(panes) do
      if pane.block_id == ctx.block_id and #panes > 1 then
        local other = panes[(i - 1 + args.offset) % #panes + 1].block_id
        must(rex.session.swap_blocks{ block_id = pane.block_id, other_block_id = other })
        return
      end
    end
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
