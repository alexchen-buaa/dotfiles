-- Floating window utilities
local M = {}

-- Adapted from neo-tree.nvim's "NC" popup border:
-- https://github.com/nvim-neo-tree/neo-tree.nvim/blob/main/lua/neo-tree/ui/popups.lua
local nc_border = {
  { "▕", "FoldColumn" },
  { " ", "StatusLine" },
  { "▏", "FoldColumn" },
  { "▏", "FoldColumn" },
  { " ", "FoldColumn" },
  { "▔", "FoldColumn" },
  { " ", "FoldColumn" },
  { "▕", "FoldColumn" },
}

-- Generic floating window opener with hardcoded defaults
function M.open_floating(buf, title, height_ratio)
  height_ratio = height_ratio or 0.6
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = math.floor(vim.o.columns * 0.6),
    height = math.floor(vim.o.lines * height_ratio),
    row = math.floor(vim.o.lines * (1 - height_ratio) / 2),
    col = math.floor(vim.o.columns * 0.2),
    style = "minimal",
    border = nc_border,
    title = { { title, "StatusLine" } },
    title_pos = "left",
  })
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  return win
end

-- Floating terminal with state management
local term_buf = nil

function M.toggle_terminal()
  if term_buf and vim.api.nvim_buf_is_valid(term_buf) then
    local wins = vim.fn.win_findbuf(term_buf)
    if #wins > 0 then
      vim.api.nvim_win_close(wins[1], true)
    else
      M.open_floating(term_buf, " Terminal ")
    end
  else
    term_buf = vim.api.nvim_create_buf(false, true)
    M.open_floating(term_buf, " Terminal ")
    vim.cmd("term")
    vim.cmd("startinsert")
    -- Enter insert mode when focusing this terminal
    vim.api.nvim_create_autocmd("BufEnter", {
      buffer = term_buf,
      callback = function()
        vim.cmd("startinsert")
      end,
    })
  end
end

-- Session-only floating prompt buffer
local prompt_buf = nil

function M.toggle_prompt()
  if not prompt_buf or not vim.api.nvim_buf_is_valid(prompt_buf) then
    prompt_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[prompt_buf].filetype = "markdown"
  end

  local wins = vim.fn.win_findbuf(prompt_buf)
  if #wins > 0 then
    vim.api.nvim_win_close(wins[1], true)
  else
    local win = M.open_floating(prompt_buf, " Prompt ", 0.3)
    vim.wo[win].wrap = true
  end
end

return M
