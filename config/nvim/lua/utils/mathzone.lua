-- Math-context detection shared by the TeX snippets and autopairs rules.
--
-- TeX buffers ask vimtex (syntax-based). Markdown buffers ask treesitter:
-- markdown_inline marks `$...$` / `$$...$$` as `latex_block`, and when the
-- latex parser is installed it is injected there, yielding `inline_formula` /
-- `displayed_equation` nodes.
local M = {}

local tex_filetypes = { tex = true, plaintex = true, latex = true }
local md_filetypes = { markdown = true }

local math_nodes = {
  inline_formula = true,
  displayed_equation = true,
  math_environment = true,
  latex_block = true,
}

-- Nodes that leave math (`\text{}`) or are never prose (code).
local text_mode_nodes = { text_mode = true }
local code_nodes = {
  code_span = true,
  fenced_code_block = true,
  indented_code_block = true,
}

function M.is_tex()
  return tex_filetypes[vim.bo.filetype] == true
end

function M.is_markdown()
  return md_filetypes[vim.bo.filetype] == true
end

-- Treesitter node for the character just before the cursor (what was just
-- typed in insert mode), after making sure the tree reflects the latest edit.
local function node_before_cursor()
  local parser = vim.treesitter.get_parser(0, nil, { error = false })
  if not parser then
    return nil
  end

  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  row = row - 1
  col = math.max(col - 1, 0)

  -- The highlighter only reparses on redraw, which happens after LuaSnip's
  -- TextChangedI check; parse the current line (incl. injections) now.
  parser:parse({ row, 0, row, col + 1 })

  local node = vim.treesitter.get_node({ pos = { row, col }, ignore_injections = false })
  local lang = parser:language_for_range({ row, col, row, col }):lang()
  return node, lang
end

local function md_in_math()
  local node = node_before_cursor()
  while node do
    local type = node:type()
    if text_mode_nodes[type] then
      return false
    end
    if math_nodes[type] then
      return true
    end
    node = node:parent()
  end
  return false
end

local function md_in_prose()
  local node, lang = node_before_cursor()
  if not node then
    return true
  end

  -- Fenced code with an injected language (```python) lives in another tree.
  if lang ~= "markdown" and lang ~= "markdown_inline" then
    return false
  end

  while node do
    local type = node:type()
    if code_nodes[type] or math_nodes[type] then
      return false
    end
    node = node:parent()
  end
  return true
end

local function tex_in_math()
  return vim.fn.exists("*vimtex#syntax#in_mathzone") == 1
    and vim.fn["vimtex#syntax#in_mathzone"]() == 1
end

function M.in_math()
  if M.is_markdown() then
    return md_in_math()
  end
  return tex_in_math()
end

-- Prose context: outside math, and (in markdown) outside code.
function M.in_text()
  if M.is_markdown() then
    return md_in_prose()
  end
  return not tex_in_math()
end

return M
