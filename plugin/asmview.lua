vim.api.nvim_create_user_command("AsmView", function(opts)
  require("asmview").show(opts.line1, opts.line2)
end, { range = true, desc = "Show assembly for selected lines" })
