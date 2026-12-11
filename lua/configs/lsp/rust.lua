return function(on_attach)
  local session = require "configs.lsp.rust.session"
  session.setup()

  on_attach = on_attach
    or function(client, bufnr)
      require("nvchad.configs.lspconfig").on_attach(client, bufnr)
    end

  vim.g.rustaceanvim = {
    tools = {},

    server = {
      on_attach = function(client, bufnr)
        on_attach(client, bufnr)

        vim.keymap.set("n", "<leader>ca", function()
          vim.cmd.RustLsp "codeAction"
        end, { silent = true, buffer = bufnr })

        vim.keymap.set("n", "K", function()
          vim.cmd.RustLsp { "hover", "actions" }
        end, { silent = true, buffer = bufnr })

        vim.keymap.set("n", "<leader>rs", function()
          session.open(bufnr)
        end, { silent = true, buffer = bufnr, desc = "Rust session features and target" })
      end,

      settings = session.settings,

      default_settings = {
        ["rust-analyzer"] = {
          cargo = {},

          check = {
            command = "clippy",
          },
        },
      },
    },

    dap = {},
  }
end
