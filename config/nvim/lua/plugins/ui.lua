-- UI and Appearance plugins
return {
  -- Treesitter for highlighting, folding and indentation
  {
    "nvim-treesitter/nvim-treesitter",
    lazy = false, -- Does NOT support lazy-loading
    build = ":TSUpdate",
  },

  -- Gruvbox colorscheme - Default contrast (medium)
  {
    "ellisonleao/gruvbox.nvim",
    priority = 1000,
    config = function()
      local palette = require("gruvbox").palette

      -- Dim a palette color toward bg0: 1 = full color, 0 = background
      local function dim(color, amount)
        local r, g, b = color:sub(2):match("(%x%x)(%x%x)(%x%x)")
        local R, G, B = palette.dark0:sub(2):match("(%x%x)(%x%x)(%x%x)")
        local mix = function(c, base)
          return math.floor(tonumber(c, 16) * amount + tonumber(base, 16) * (1 - amount) + 0.5)
        end
        return ("#%02x%02x%02x"):format(mix(r, R), mix(g, G), mix(b, B))
      end

      require("gruvbox").setup({
        transparent_mode = false,
        overrides = {
          DiffText = { bg = palette.dark_green, fg = "none" }, -- fg=none keeps syntax colors
          DiffDelete = { bg = dim(palette.dark_red, 0.6), fg = palette.neutral_red },
        },
      })
      vim.cmd("colorscheme gruvbox")
    end,
  },

  -- Status line
  {
    "nvim-lualine/lualine.nvim",
    dependencies = { "nvim-tree/nvim-web-devicons" },
    config = function()
      require("lualine").setup({
        options = {
          theme = "gruvbox",
          section_separators = { left = "", right = "" },
          component_separators = { left = "|", right = "|" },
        },
      })
    end,
  },

  -- Show current code context (function/class) at top of screen
  {
    "nvim-treesitter/nvim-treesitter-context",
    opts = {
      max_lines = 1,
      trim_scope = "inner",
    },
  },

  -- Notifications and LSP progress messages
  {
    "j-hui/fidget.nvim",
    opts = {
      --options
    },
  },

  -- Markdown preview
  {
    "OXY2DEV/markview.nvim",
    lazy = false,
  },
}
