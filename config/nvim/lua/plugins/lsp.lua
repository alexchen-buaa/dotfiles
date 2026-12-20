-- LSP, Completion, and Treesitter plugins
return {
  -- Mason: Package manager for LSP servers, DAP, linters, formatters
  {
    "williamboman/mason.nvim",
    config = function()
      require("mason").setup()
    end,
  },

  -- Mason-lspconfig: Bridge between mason and nvim-lspconfig
  {
    "williamboman/mason-lspconfig.nvim",
    opts = {
      auto_install = true,
    },
    config = function()
      require("mason-lspconfig").setup({
        ensure_installed = {
          "pyrefly",
          "ruff",
          "bashls",
          "lua_ls",
          "texlab",
          "markdown_oxide",
        },
        automatic_installation = true,
      })
    end,
  },

  -- nvim-lspconfig: LSP server configurations
  {
    "neovim/nvim-lspconfig",
    config = function()
      -- LSP Keymaps (set up via autocmd when LSP attaches)
      vim.api.nvim_create_autocmd("LspAttach", {
        callback = function(args)
          local bufnr = args.buf
          local opts = { noremap = true, silent = true, buffer = bufnr }

          -- Keymaps
          -- Overrides of Vim builtins (only active when LSP attaches):
          --   gD, gd: tag-based declaration/definition
          --   K:      keywordprg / man lookup
          --   gs:     :sleep (useless)
          vim.keymap.set('n', 'gD', vim.lsp.buf.declaration, opts)
          vim.keymap.set('n', 'gd', vim.lsp.buf.definition, opts)
          vim.keymap.set('n', 'K', vim.lsp.buf.hover, opts)
          vim.keymap.set('n', 'gs', vim.lsp.buf.signature_help, opts)
          -- Neovim builtins (no need to set):
          --   grr: references
          --   grn: rename
          --   gra: code action
          --   gri: implementation
          -- No Neovim builtin for these:
          vim.keymap.set('n', '<leader>wa', vim.lsp.buf.add_workspace_folder, opts)
          vim.keymap.set('n', '<leader>wr', vim.lsp.buf.remove_workspace_folder, opts)
          vim.keymap.set('n', '<leader>wl', function()
            print(vim.inspect(vim.lsp.buf.list_workspace_folders()))
          end, opts)
          vim.keymap.set('n', '<leader>D', vim.lsp.buf.type_definition, opts)
          vim.keymap.set('n', '<leader>cf', vim.lsp.buf.format, opts)
        end,
      })

      -- Enable language servers (uses nvim-lspconfig configs automatically)
      vim.lsp.enable({ 'pyrefly', 'ruff', 'bashls', 'lua_ls', 'texlab' })

      -- Pyrefly: IDE features only; diagnostics muted, ruff handles those
      vim.lsp.config('pyrefly', {
        handlers = {
          ['textDocument/publishDiagnostics'] = function() end,
        },
      })

      -- markdown-oxide: Obsidian vaults only (default root markers include .git,
      -- which would start it on every README in a repo)
      vim.lsp.config('markdown_oxide', {
        root_markers = { '.obsidian' },
        workspace_required = true,
        -- Its semantic tokens (link highlighting) re-resolve every link against
        -- the whole vault, and nvim re-requests them on each edit: on a ~2k-note
        -- vault that kept ~1.2 cores busy while typing. Treesitter and markview
        -- already highlight links.
        on_attach = function(client)
          client.server_capabilities.semanticTokensProvider = nil
        end,
      })

      local on_attach_ruff = function(client, _)
        if client.name == "ruff" then
          -- Disable ruff hover in favor of pyrefly
          client.server_capabilities.hoverProvider = false
        end
      end

      vim.lsp.config('ruff', {
        on_attach = on_attach_ruff,
      })

      vim.lsp.config('bashls', {
        settings = {
          bashIde = {
            shfmt = {
              caseIndent = true,
            }
          }
        }
      })

      -- Customize lua_ls settings
      vim.lsp.config('lua_ls', {
        settings = {
          Lua = {
            diagnostics = {
              globals = { 'vim' },
            },
            workspace = {
              library = vim.api.nvim_get_runtime_file('', true),
              checkThirdParty = false,
            },
            telemetry = {
              enable = false,
            },
          },
        },
      })

      vim.lsp.config('texlab', {
        settings = {
          texlab = {
            diagnostics = {
              ignoredPatterns = { "Overfull", "Underfull" },
            },
          },
        },
      })
    end,
  },
}
