-- LaTeX math snippets (ported from Obsidian Latex Suite), used by tex and
-- markdown buffers.
--
-- Performance model: LuaSnip tests *every* autosnippet trigger against the
-- line on every keystroke in insert mode, in priority order, and the first
-- match wins. Trigger matching is therefore the hot path, not expansion.
--
-- So instead of one Lua-pattern snippet per variant (33 Greek letters x 25
-- suffixes alone made ~800), each family is a single snippet with a
-- hand-written matcher that:
--   1. rejects on the last byte of the line (almost every keystroke), then
--   2. resolves the variant with plain byte checks and table lookups.
-- No trigger calls string.find/match: with ~1000 pattern triggers the old
-- scan thrashed LuaJIT and cost 20-80ms per keystroke; this one takes ~5us.
--
-- Families keep the original snippets' relative order and priorities, so
-- "first match wins" resolves exactly as before.
local ls = require("luasnip")
local s = ls.snippet
local t = ls.text_node
local i = ls.insert_node
local f = ls.function_node

local rep = require("luasnip.extras").rep
local fmta = require("luasnip.extras.fmt").fmta

local M = {
  regular = {},
  auto = {},
}

-- ---------------------------------------------------------------------------
-- Context predicates (vimtex in TeX, treesitter in markdown). Only evaluated
-- after a trigger matched.

local mathzone = require("utils.mathzone")
local in_math = mathzone.in_math
local in_text = mathzone.in_text

local function in_tex_text()
  return mathzone.is_tex() and in_text()
end

local function in_md_text()
  return mathzone.is_markdown() and in_text()
end

local function blank_line()
  return vim.api.nvim_get_current_line():match("^%s*$") ~= nil
end

local function display_math()
  return in_math() and blank_line()
end

local function inline_math()
  return in_math() and not blank_line()
end

-- ---------------------------------------------------------------------------
-- Byte-level matching helpers. `byte(line, 0)` and out-of-range indices yield
-- nil, which every predicate treats as "no such character".

local byte, sub = string.byte, string.sub

local BACKSLASH, SPACE, UNDERSCORE = 92, 32, 95
local LBRACE, RBRACE = 123, 125

local function is_alpha(b)
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122))
end

local function is_digit(b)
  return b ~= nil and b >= 48 and b <= 57
end

-- Word-trigger boundary: LuaSnip's wordTrig class ([%w_]) plus backslash, so a
-- trigger word never fires inside a typed command (`\hat`, `\sum`, `\text`).
local function continues_word(b)
  return is_alpha(b) or is_digit(b) or b == UNDERSCORE or b == BACKSLASH
end

local function set_of(list)
  local set = {}
  for _, v in ipairs(list) do
    set[v] = true
  end
  return set
end

-- Does `line` end with `suffix`? `last` is suffix's final byte (cheap reject).
local function ends_with(line, n, suffix, last)
  return byte(line, n) == last and n >= #suffix and sub(line, n - #suffix + 1) == suffix
end

-- Start of the run of ASCII letters ending at `stop` (stop + 1 if empty).
local function letters_from(line, stop)
  local j = stop
  while is_alpha(byte(line, j)) do
    j = j - 1
  end
  return j + 1
end

-- If line[1..stop] ends with `\name` (name = maximal letter run), return name.
local function command_ending_at(line, stop)
  local from = letters_from(line, stop)
  if from <= stop and byte(line, from - 1) == BACKSLASH then
    return sub(line, from, stop)
  end
end

-- ---------------------------------------------------------------------------
-- Snippet constructors.

local function cap(index)
  return f(function(_, snip)
    return snip.captures[index]
  end)
end

local function merge_nodes(...)
  local merged = {}
  for _, chunk in ipairs({ ... }) do
    for _, node in ipairs(chunk) do
      merged[#merged + 1] = node
    end
  end
  return merged
end

-- Autosnippet whose trigger is decided by `matcher(line_to_cursor)`, which
-- returns the matched text (removed on expansion) and a captures list, or nil.
-- `trig` is only a label. Matchers enforce their own boundaries (LuaSnip's
-- wordTrig is off).
local function add_auto(trig, matcher, body, opts)
  opts = opts or {}
  table.insert(M.auto, s({
    trig = trig,
    trigEngine = function()
      return matcher
    end,
    wordTrig = false,
    priority = opts.priority,
    condition = opts.condition,
    snippetType = "autosnippet",
  }, body))
end

-- Fixed-string trigger. With `word`, it must not continue a word or command.
local function literal(trigger, word)
  local last, len = byte(trigger, -1), #trigger
  return function(line)
    local n = #line
    if ends_with(line, n, trigger, last) and not (word and continues_word(byte(line, n - len))) then
      return trigger, {}
    end
  end
end

local function lit_opts(opts)
  opts = vim.tbl_extend("force", { condition = in_math }, opts or {})
  if opts.wordTrig == nil then
    opts.wordTrig = true
  end
  return opts
end

local function add_lit(trig, body, opts)
  opts = lit_opts(opts)
  add_auto(trig, literal(trig, opts.wordTrig), body, opts)
end

local function add_lit_text(trig, text, opts)
  add_lit(trig, t(text), opts)
end

local function add_lit_fmt(trig, template, nodes, opts)
  add_lit(trig, fmta(template, nodes), opts)
end

-- Regular (Tab-expanded) snippets aren't scanned per keystroke; plain LuaSnip.
local function add_regular(trig, template, nodes, opts)
  opts = opts or {}
  table.insert(M.regular, s({
    trig = trig,
    regTrig = opts.regTrig,
    wordTrig = opts.wordTrig ~= false,
    condition = opts.condition,
  }, fmta(template, nodes)))
end

-- ---------------------------------------------------------------------------
-- Trigger families. Each comment gives the original Lua pattern it replaces.

-- Many fixed strings, one snippet. Equivalent to one `literal` snippet per
-- item in list order: among items that match, the earliest wins.
local function add_symbol_table(items, opts)
  local by_trig, lengths, last_bytes = {}, {}, {}
  for index, item in ipairs(items) do
    by_trig[item.trig] = {
      index = index,
      trig = item.trig,
      body = item.body,
      word = item.wordTrig ~= false,
    }
    lengths[#item.trig] = true
    last_bytes[byte(item.trig, -1)] = true
  end
  local lens = vim.tbl_keys(lengths)
  table.sort(lens)

  add_auto("<symbol>", function(line)
    local n = #line
    if not last_bytes[byte(line, n)] then
      return nil
    end
    local best
    for k = 1, #lens do
      local len = lens[k]
      if len > n then
        break
      end
      local item = by_trig[sub(line, n - len + 1)]
      if item and (best == nil or item.index < best.index)
        and not (item.word and continues_word(byte(line, n - len))) then
        best = item
      end
    end
    if best then
      return best.trig, { best.body }
    end
  end, cap(1), opts)
end

-- `\<name><suffix>` for name in `names`, trying `suffixes` in order.
-- Replaces one `\(name)suffix` pattern per (name, suffix).
local function command_then(names, suffixes)
  local lasts = {}
  for k, suffix in ipairs(suffixes) do
    lasts[k] = byte(suffix, -1)
  end
  return function(line)
    local n = #line
    for k = 1, #suffixes do
      local suffix = suffixes[k]
      if ends_with(line, n, suffix, lasts[k]) then
        local stop = n - #suffix
        local name = command_ending_at(line, stop)
        if name and names[name] then
          return sub(line, stop - #name), { name }
        end
      end
    end
  end
end

-- `([^%a\\])(name)` or `^(name)`: a whole word from `names`, at line start or
-- after a non-letter other than backslash. Captures: (preceding char or "",
-- name); at line start `from - 1` is 0, where byte() is nil and sub() is "".
local function bare_word(names, max_len)
  return function(line)
    local n = #line
    if not is_alpha(byte(line, n)) then
      return nil
    end
    local from = letters_from(line, n)
    if n - from >= max_len or byte(line, from - 1) == BACKSLASH then
      return nil
    end
    local name = sub(line, from)
    if names[name] then
      return sub(line, from - 1), { sub(line, from - 1, from - 1), name }
    end
  end
end

-- `([^\\])(name)` or `^(name)` for each name in order: name may follow any
-- character except a backslash (so `arcsin` wins over `sin` by list order).
local function unescaped_suffix(names)
  local lasts = {}
  for k, name in ipairs(names) do
    lasts[k] = byte(name, -1)
  end
  return function(line)
    local n = #line
    for k = 1, #names do
      local name = names[k]
      if ends_with(line, n, name, lasts[k]) then
        local before = n - #name
        if byte(line, before) ~= BACKSLASH then
          return sub(line, before), { sub(line, before, before), name }
        end
      end
    end
  end
end

-- `([^%a\\])([A-Za-z])suffix` and `^([A-Za-z])suffix`: a lone letter followed
-- by `suffix`. Captures: (preceding char or "", letter).
local function letter_then(suffix)
  local last = byte(suffix, -1)
  return function(line)
    local n = #line
    if not ends_with(line, n, suffix, last) then
      return nil
    end
    local at = n - #suffix
    if not is_alpha(byte(line, at)) then
      return nil
    end
    if at == 1 then
      return line, { "", sub(line, 1, 1) }
    end
    local before = byte(line, at - 1)
    if is_alpha(before) or before == BACKSLASH then
      return nil
    end
    return sub(line, at - 1), { sub(line, at - 1, at - 1), sub(line, at, at) }
  end
end

-- `\(name)([A-Za-z])`: command followed directly by a letter. `names` maps
-- name -> true, or "no_h" to reject a following h/H (so `\sinh` survives).
local function command_then_letter(names)
  return function(line)
    local n = #line
    local b = byte(line, n)
    if not is_alpha(b) then
      return nil
    end
    local name = command_ending_at(line, n - 1)
    local rule = name and names[name]
    if not rule or (rule == "no_h" and (b == 104 or b == 72)) then
      return nil
    end
    return sub(line, n - 1 - #name), { name, sub(line, n, n) }
  end
end

-- ---------------------------------------------------------------------------
-- Data.

local greek = {
  "alpha",
  "beta",
  "eta",
  "gamma",
  "Gamma",
  "delta",
  "Delta",
  "zeta",
  "theta",
  "Theta",
  "vartheta",
  "iota",
  "kappa",
  "lambda",
  "Lambda",
  "mu",
  "nu",
  "xi",
  "Xi",
  "pi",
  "Pi",
  "rho",
  "sigma",
  "Sigma",
  "tau",
  "phi",
  "Phi",
  "varphi",
  "psi",
  "Psi",
  "chi",
  "omega",
  "Omega",
}

local trig_functions = {
  "arcsin",
  "sin",
  "arccos",
  "cos",
  "arctan",
  "tan",
  "csc",
  "sec",
  "cot",
}

local hyperbolic_functions = {
  "sinh",
  "cosh",
  "tanh",
  "coth",
}

local letter_modifiers = {
  { trig = "hat", body = "\\hat{<>}" },
  { trig = "bar", body = "\\bar{<>}" },
  { trig = "dot", body = "\\dot{<>}", priority = -1 },
  { trig = "ddot", body = "\\ddot{<>}", priority = 1 },
  { trig = "tilde", body = "\\tilde{<>}" },
  { trig = "und", body = "\\underline{<>}" },
  { trig = "vec", body = "\\vec{<>}" },
}

local greek_modifiers = {
  { trig = "hat", body = "\\hat{\\<>}" },
  { trig = "dot", body = "\\dot{\\<>}", priority = 1999 },
  { trig = "ddot", body = "\\ddot{\\<>}", priority = 2001 },
  { trig = "bar", body = "\\bar{\\<>}" },
  { trig = "vec", body = "\\vec{\\<>}" },
  { trig = "tilde", body = "\\tilde{\\<>}" },
  { trig = "und", body = "\\underline{\\<>}" },
}

local static_math = {
  { trig = "eps", body = "\\epsilon" },
  { trig = "vareps", body = "\\varepsilon" },
  { trig = "conj", body = "^{*}" },
  { trig = "Re", body = "\\mathrm{Re}" },
  { trig = "Im", body = "\\mathrm{Im}" },
  { trig = "top", body = "\\top" },
  { trig = "trace", body = "\\mathrm{Tr}" },
  { trig = "cb", body = "^{3}" },
  { trig = "invs", body = "^{-1}" },
  { trig = "xnn", body = "x_{n}" },
  { trig = "xii", body = "x_{i}" },
  { trig = "xjj", body = "x_{j}" },
  { trig = "xp1", body = "x_{n+1}" },
  { trig = "ynn", body = "y_{n}" },
  { trig = "yii", body = "y_{i}" },
  { trig = "yjj", body = "y_{j}" },
  { trig = "snn", body = "s_{n}" },
  { trig = "sp1", body = "s_{n+1}" },
  { trig = "ooo", body = "\\infty" },
  { trig = "sum", body = "\\sum" },
  { trig = "prod", body = "\\prod" },
  { trig = "+-", body = "\\pm", wordTrig = false },
  { trig = "-+", body = "\\mp", wordTrig = false },
  { trig = "...", body = "\\dots", wordTrig = false },
  { trig = "nabl", body = "\\nabla" },
  { trig = "times", body = "\\times" },
  { trig = "xx", body = "\\times" },
  { trig = "**", body = "\\cdot", wordTrig = false },
  { trig = "para", body = "\\parallel" },
  { trig = "===", body = "\\equiv", wordTrig = false },
  { trig = "!=", body = "\\neq", wordTrig = false },
  { trig = ">=", body = "\\geq", wordTrig = false },
  { trig = "<=", body = "\\leq", wordTrig = false },
  { trig = "neq", body = "\\neq" },
  { trig = "geq", body = "\\geq" },
  { trig = "leq", body = "\\leq" },
  { trig = ">>", body = "\\gg", wordTrig = false },
  { trig = "<<", body = "\\ll", wordTrig = false },
  { trig = "simm", body = "\\sim" },
  { trig = "sim=", body = "\\simeq", wordTrig = false },
  { trig = "prop", body = "\\propto" },
  { trig = "<->", body = "\\leftrightarrow ", wordTrig = false },
  { trig = "->", body = "\\to", wordTrig = false },
  { trig = "!>", body = "\\mapsto", wordTrig = false },
  { trig = "=>", body = "\\implies", wordTrig = false },
  { trig = "=<", body = "\\impliedby", wordTrig = false },
  { trig = "and", body = "\\cap" },
  { trig = "orr", body = "\\cup" },
  { trig = "inn", body = "\\in" },
  { trig = "notin", body = "\\not\\in" },
  { trig = "\\\\\\", body = "\\setminus", wordTrig = false },
  { trig = "sub=", body = "\\subseteq", wordTrig = false },
  { trig = "sup=", body = "\\supseteq", wordTrig = false },
  { trig = "eset", body = "\\emptyset" },
  { trig = "exists", body = "\\exists" },
  { trig = "LL", body = "\\mathcal{L}" },
  { trig = "HH", body = "\\mathcal{H}" },
  { trig = "TT", body = "\\mathcal{T}" },
  { trig = "SS", body = "\\mathcal{S}" },
  { trig = "AA", body = "\\mathcal{A}" },
  { trig = "DD", body = "\\mathcal{D}" },
  { trig = "CC", body = "\\mathbb{C}" },
  { trig = "RR", body = "\\mathbb{R}" },
  { trig = "ZZ", body = "\\mathbb{Z}" },
  { trig = "NN", body = "\\mathbb{N}" },
  { trig = "EE", body = "\\mathbb{E}" },
  { trig = "PP", body = "\\mathbb{P}" },
  { trig = "arg", body = "\\arg" },
  { trig = "max", body = "\\max" },
  { trig = "min", body = "\\min" },
  { trig = "inf", body = "\\inf" },
  { trig = "sup", body = "\\sup" },
  { trig = "ddt", body = "\\frac{d}{dt} " },
  { trig = "oint", body = "\\oint" },
  { trig = "iint", body = "\\iint" },
  { trig = "iiint", body = "\\iiint" },
  { trig = "kbt", body = "k_{B}T" },
  { trig = "msun", body = "M_{\\odot}" },
  { trig = "dag", body = "^{\\dagger}" },
  { trig = "o+", body = "\\oplus ", wordTrig = false },
  { trig = "ox", body = "\\otimes " },
  { trig = "he4", body = "{}^{4}_{2}He " },
  { trig = "he3", body = "{}^{3}_{2}He " },
}

local greek_set = set_of(greek)
local GREEK_MAX_LEN = 8 -- "vartheta"

-- ---------------------------------------------------------------------------
-- Document and environment scaffolding.

add_lit_fmt("mk", "$<>$", { i(1) }, { condition = in_text })
add_lit_fmt("dm", "\\[\n  <>\n\\]", { i(1) }, { condition = in_tex_text })
add_lit_fmt("dm", "$$\n<>\n$$", { i(1) }, { condition = in_md_text })
add_lit_fmt("eqnn", "\\begin{equation}\n  <>\n\\end{equation}", { i(1) }, {
  condition = in_tex_text,
})
add_regular("beg", "\\begin{<>}\n<>\n\\end{<>}", { i(1), i(2), rep(1) })

-- ---------------------------------------------------------------------------
-- Core math literals and operators.

add_symbol_table(static_math, { condition = in_math })

add_lit_fmt("text", "\\text{<>}<>", { i(1), i(0) })
add_lit_fmt("\"", "\\text{<>}<>", { i(1), i(0) }, { wordTrig = false })
add_lit_fmt("rd", "^{<>}<>", { i(1), i(0) })
add_lit_fmt("_", "_{<>}<>", { i(1), i(0) }, { wordTrig = false })
add_lit_fmt("sts", "_\\text{<>}", { i(1) })
add_lit_fmt("sq", "\\sqrt{ <> }<>", { i(1), i(0) })
add_lit_fmt("//", "\\frac{<>}{<>}<>", { i(1), i(2), i(0) }, { wordTrig = false })
add_lit_fmt("ee", "e^{ <> }<>", { i(1), i(0) })
add_lit_fmt("bf", "\\mathbf{<>}", { i(1) })
add_lit_fmt("rm", "\\mathrm{<>}<>", { i(1), i(0) })
add_lit_fmt("hat", "\\hat{<>}<>", { i(1), i(0) })
add_lit_fmt("bar", "\\bar{<>}<>", { i(1), i(0) })
add_lit_fmt("dot", "\\dot{<>}<>", { i(1), i(0) }, { priority = -1 })
add_lit_fmt("ddot", "\\ddot{<>}<>", { i(1), i(0) })
add_lit_text("cdot", "\\cdot")
add_lit_text("ldot", "\\ldot")
add_lit_fmt("tilde", "\\tilde{<>}<>", { i(1), i(0) })
add_lit_fmt("und", "\\underline{<>}<>", { i(1), i(0) })
add_lit_fmt("vec", "\\vec{<>}<>", { i(1), i(0) })

-- ---------------------------------------------------------------------------
-- Letter-based postfix snippets.

-- ([A-Za-z])(%d) -> x_{1}
add_auto("<letter><digit>", function(line)
  local n = #line
  if is_digit(byte(line, n)) and is_alpha(byte(line, n - 1)) then
    return sub(line, n - 1), { sub(line, n - 1, n - 1), sub(line, n, n) }
  end
end, fmta("<>_{<>}", { cap(1), cap(2) }), { condition = in_math, priority = -1 })

-- ([A-Za-z])_(%d%d) -> x_{12}
add_auto("<letter>_<digit><digit>", function(line)
  local n = #line
  if is_digit(byte(line, n)) and is_digit(byte(line, n - 1))
    and byte(line, n - 2) == UNDERSCORE and is_alpha(byte(line, n - 3)) then
    return sub(line, n - 3), { sub(line, n - 3, n - 3), sub(line, n - 1) }
  end
end, fmta("<>_{<>}", { cap(1), cap(2) }), { condition = in_math })

-- Lone letter + postfix: xrd -> x^{}, xhat -> \hat{x}, x,. -> \mathbf{x}.
local function add_letter_postfix(suffix, template, nodes_fn, priority)
  add_auto("<letter>" .. suffix, letter_then(suffix),
    fmta("<>" .. template, merge_nodes({ cap(1) }, nodes_fn(cap(2)))),
    { condition = in_math, priority = priority })
end

local function just(node)
  return { node }
end

add_letter_postfix("rd", "<>^{<>}<>", function(letter)
  return { letter, i(1), i(0) }
end, 10)
add_letter_postfix("cb", "<>^{3}", just, 10)
add_letter_postfix("conj", "<>^{*}", just, 10)

-- (char, name) -> char .. "\\" .. name
local function backslash_body()
  return f(function(_, snip)
    return snip.captures[1] .. "\\" .. snip.captures[2]
  end)
end

-- ([^\\])(exp) -> \exp, ...
add_auto("<char>exp|log|ln|det", unescaped_suffix({ "exp", "log", "ln", "det" }),
  backslash_body(), { condition = in_math })

for _, modifier in ipairs(letter_modifiers) do
  add_letter_postfix(modifier.trig, modifier.body, just, modifier.priority)
end

for _, suffix in ipairs({ ",.", ".," }) do
  add_letter_postfix(suffix, "\\mathbf{<>}", just)
end

-- \hat{([A-Za-z])}(%d) -> \hat{x}_{1}; same for \vec, \mathbf.
local subscript_wrappers = set_of({ "hat", "vec", "mathbf" })
add_auto("\\hat|vec|mathbf{<letter>}<digit>", function(line)
  local n = #line
  if not (is_digit(byte(line, n)) and byte(line, n - 1) == RBRACE
      and is_alpha(byte(line, n - 2)) and byte(line, n - 3) == LBRACE) then
    return nil
  end
  local name = command_ending_at(line, n - 4)
  if name and subscript_wrappers[name] then
    return sub(line, n - 4 - #name), { name, sub(line, n - 2, n - 2), sub(line, n, n) }
  end
end, fmta("\\<>{<>}_{<>}", { cap(1), cap(2), cap(3) }), { condition = in_math })

-- ---------------------------------------------------------------------------
-- Compatibility rewrites for combined autosnippets.

add_regular("\\sum", "\\sum_{<> = <>}^{<>} <>", {
  i(1, "i"),
  i(2, "1"),
  i(3, "N"),
  i(0),
}, { condition = in_math, wordTrig = false })

add_regular("\\prod", "\\prod_{<> = <>}^{<>} <>", {
  i(1, "i"),
  i(2, "1"),
  i(3, "N"),
  i(0),
}, { condition = in_math, wordTrig = false })

add_lit_fmt("lim", "\\lim_{ <> \\to <> } <>", {
  i(1, "n"),
  i(2, "\\infty"),
  i(0),
})

for _, item in ipairs({
  { trig = "\\sup=", body = "\\supseteq" },
  { trig = "\\arg\\max", body = "\\operatorname*{arg\\,max}" },
  { trig = "\\arg\\min", body = "\\operatorname*{arg\\,min}" },
  { trig = "\\argmax", body = "\\operatorname*{arg\\,max}" },
  { trig = "\\argmin", body = "\\operatorname*{arg\\,min}" },
}) do
  add_lit_text(item.trig, item.body, { wordTrig = false, priority = 2000 })
end

-- ---------------------------------------------------------------------------
-- Greek letters: one snippet per rule, the letter resolved by set lookup.

local function greek_postfix(label, suffixes, template, nodes_fn, priority)
  add_auto("\\<greek>" .. label, command_then(greek_set, suffixes),
    fmta(template, nodes_fn(cap(1))), { condition = in_math, priority = priority })
end

-- \alpha,. -> \boldsymbol{\alpha}
greek_postfix(",.", { ",.", ".," }, "\\boldsymbol{\\<>}", just)

-- ([^%a\\])(alpha) -> \alpha
add_auto("<char><greek>", bare_word(greek_set, GREEK_MAX_LEN), backslash_body(),
  { condition = in_math })

-- \(alpha)([A-Za-z]) -> \alpha x
add_auto("\\<greek><letter>", command_then_letter(greek_set),
  fmta("\\<> <>", { cap(1), cap(2) }), { condition = in_math })

greek_postfix(" sr", { " sr" }, "\\<>^{2}", just)
greek_postfix("cb", { " cb", "cb" }, "\\<>^{3}", just, 2000)
greek_postfix("rd", { " rd", "rd" }, "\\<>^{<>}<>", function(letter)
  return { letter, i(1), i(0) }
end, 2000)
greek_postfix("conj", { " conj", "conj" }, "\\<>^{*}", just, 2000)

for _, modifier in ipairs(greek_modifiers) do
  greek_postfix(modifier.trig, { " " .. modifier.trig, modifier.trig }, modifier.body, just,
    modifier.priority or 2000)
end

-- ---------------------------------------------------------------------------
-- Calculus and named operators.

add_regular("par", "\\frac{ \\partial <> }{ \\partial <> } <>", {
  i(1, "y"),
  i(2, "x"),
  i(0),
}, { condition = in_math })

add_regular("pa([A-Za-z])([A-Za-z])", "\\frac{ \\partial <> }{ \\partial <> } ", {
  cap(1),
  cap(2),
}, { condition = in_math, regTrig = true, wordTrig = false })

-- ([^\\])int -> \int
add_auto("<char>int", unescaped_suffix({ "int" }), backslash_body(),
  { condition = in_math, priority = -1 })

add_regular("\\int", "\\int <> \\, d<> <>", {
  i(1),
  i(2, "x"),
  i(0),
}, { condition = in_math, wordTrig = false })

add_lit_fmt("dint", "\\int_{<>}^{<>} <> \\, d<> <>", {
  i(1, "0"),
  i(2, "1"),
  i(3),
  i(4, "x"),
  i(0),
})

-- ([^\\])(sin) -> \sin
add_auto("<char><trig>", unescaped_suffix(trig_functions), backslash_body(),
  { condition = in_math })

-- \(sin)([A-GI-Za-gi-z]) -> \sin x, \(sinh)([A-Za-z]) -> \sinh x
local spaced_commands = {}
for _, name in ipairs(trig_functions) do
  spaced_commands[name] = "no_h"
end
for _, name in ipairs(hyperbolic_functions) do
  spaced_commands[name] = true
end
add_auto("\\<function><letter>", command_then_letter(spaced_commands),
  fmta("\\<> <>", { cap(1), cap(2) }), { condition = in_math })

-- ---------------------------------------------------------------------------
-- Physics, chemistry, and common math environments.

add_lit_fmt("bra", "\\bra{<>} <>", { i(1), i(0) })
add_lit_fmt("ket", "\\ket{<>} <>", { i(1), i(0) })
add_lit_fmt("brk", "\\braket{ <> | <> } <>", { i(1), i(2), i(0) })
add_lit_fmt("outer", "\\ket{<>} \\bra{<>} <>", { i(1, "\\psi"), rep(1), i(0) })

add_lit_fmt("pu", "\\pu{ <> }", { i(1) })
add_lit_fmt("cee", "\\ce{ <> }", { i(1) })
add_lit_fmt("iso", "{}^{<>}_{<>}<>", { i(1, "4"), i(2, "2"), i(3, "He") })

for _, item in ipairs({
  { trig = "pmat", env = "pmatrix" },
  { trig = "bmat", env = "bmatrix" },
  { trig = "Bmat", env = "Bmatrix" },
  { trig = "vmat", env = "vmatrix" },
  { trig = "Vmat", env = "Vmatrix" },
  { trig = "matrix", env = "matrix" },
}) do
  local open, close = "\\begin{" .. item.env .. "}", "\\end{" .. item.env .. "}"
  add_lit_fmt(item.trig, open .. "\n<>\n" .. close, { i(1) }, { condition = display_math })
  add_lit_fmt(item.trig, open .. "<>" .. close, { i(1) }, {
    condition = inline_math,
    priority = -1,
  })
end

for _, item in ipairs({
  { trig = "cases", body = "\\begin{cases}\n<>\n\\end{cases}" },
  { trig = "align", body = "\\begin{aligned}\n<>\n\\end{aligned}" },
  { trig = "array", body = "\\begin{array}\n<>\n\\end{array}" },
}) do
  add_lit_fmt(item.trig, item.body, { i(1) })
end

for _, item in ipairs({
  { trig = "ip", body = "\\langle <> \\rangle <>" },
  { trig = "norm", body = "\\lvert <> \\rvert <>", priority = 1 },
  { trig = "Norm", body = "\\lVert <> \\rVert <>", priority = 1 },
  { trig = "ceil", body = "\\lceil <> \\rceil <>" },
  { trig = "floor", body = "\\lfloor <> \\rfloor <>" },
  { trig = "mod", body = "|<>|<>" },
  { trig = "lr(", body = "\\left( <> \\right) <>" },
  { trig = "lr{", body = "\\left\\{ <> \\right\\} <>" },
  { trig = "lr[", body = "\\left[ <> \\right] <>" },
  { trig = "lr|", body = "\\left| <> \\right| <>" },
  { trig = "lrn", body = "\\left\\| <> \\right\\| <>" },
  { trig = "set", body = "\\{ <> \\}<>" },
}) do
  add_lit_fmt(item.trig, item.body, { i(1), i(0) }, { priority = item.priority })
end

add_lit("lra", { t("\\left< "), i(1), t(" \\right> "), i(0) })

add_lit_fmt("tayl", "<>(<> + <>) = <>(<>) + <>'(<>)<> + <>''(<>) \\frac{<>^{2}}{2!} + \\dots<>", {
  i(1, "f"),
  i(2, "x"),
  i(3, "h"),
  rep(1),
  rep(2),
  rep(1),
  rep(2),
  rep(3),
  rep(1),
  rep(2),
  rep(3),
  i(0),
})

-- iden(%d) -> n x n identity pmatrix
add_auto("iden<digit>", function(line)
  local n = #line
  if is_digit(byte(line, n)) and n >= 5 and sub(line, n - 4, n - 1) == "iden" then
    return sub(line, n - 4), { sub(line, n, n) }
  end
end, f(function(_, snip)
  -- Multi-line text must be a list of lines. Docstring generation passes a
  -- placeholder capture ("$CAPTURE1"), hence the fallback size.
  local size = tonumber(snip.captures[1]) or 2
  local lines = { "\\begin{pmatrix}" }
  for row = 1, size do
    local cols = {}
    for col = 1, size do
      cols[#cols + 1] = row == col and "1" or "0"
    end
    lines[#lines + 1] = table.concat(cols, " & ") .. (row < size and " \\\\" or "")
  end
  lines[#lines + 1] = "\\end{pmatrix}"
  return lines
end), { condition = in_math })

return M
