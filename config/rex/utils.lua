-- Helpers shared by the action modules
local M = {}

M.TERMINAL = "com.superlogical.terminal"

function M.must(result, err)
  if err ~= nil then
    error(err, 0)
  end
  return result
end

function M.foreground(ctx)
  if not ctx.block_id then
    return nil
  end
  local process = rex.block.call(M.TERMINAL, "process", { block_id = ctx.block_id })
  return process and process.foreground
end

-- Tiled panes of the active tab, in layout order (left-to-right,
-- top-to-bottom), as { block_id, rect } with rect = { x, y, w, h } in
-- fractions of the window, the same units as layer bounds
local function collect_panes(node, out)
  if node.block_id then
    table.insert(out, node)
  elseif node.split then
    collect_panes(node.split.before, out)
    collect_panes(node.split.after, out)
  end
  return out
end

function M.tiled_panes()
  local view = M.must(rex.session.view{})
  local panes = {}
  for _, window in ipairs(view.windows) do
    if window.window_id == view.active_window_id then
      for _, layer in ipairs(window.layers) do
        if layer.kind == "tiled" then
          collect_panes(layer.layout, panes)
        end
      end
    end
  end
  return panes
end

return M
