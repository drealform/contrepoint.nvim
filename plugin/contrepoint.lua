if vim.g.loaded_contrepoint then
  return
end
vim.g.loaded_contrepoint = true

if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("contrepoint.nvim needs Neovim 0.10 or later", vim.log.levels.ERROR)
  return
end

local subcommands = {
  connect = function()
    require("contrepoint").connect({ reason = "command" })
  end,
  disconnect = function()
    require("contrepoint").disconnect()
  end,
  focus = function()
    require("contrepoint").focus_app()
  end,
  status = function()
    vim.notify("Contrepoint: " .. require("contrepoint").status(), vim.log.levels.INFO)
  end,
  log = function()
    require("contrepoint.log").show()
  end,
  install = function()
    require("contrepoint.install").run()
  end,
}

vim.api.nvim_create_user_command("Contrepoint", function(cmd)
  local name = cmd.fargs[1] or "status"
  local fn = subcommands[name]
  if not fn then
    local names = vim.tbl_keys(subcommands)
    table.sort(names)
    vim.notify("Contrepoint: unknown subcommand " .. name .. " (one of: " .. table.concat(names, ", ") .. ")", vim.log.levels.ERROR)
    return
  end
  -- Used without setup(): the defaults, but no automatic connection beyond this command.
  if not require("contrepoint.config").did_setup then
    require("contrepoint").setup({ auto_connect = false })
  end
  fn()
end, {
  nargs = "?",
  desc = "Contrepoint: connect, disconnect, focus, status, log, install",
  complete = function(arg)
    local out = {}
    for name in pairs(subcommands) do
      if name:find("^" .. vim.pesc(arg)) then
        out[#out + 1] = name
      end
    end
    table.sort(out)
    return out
  end,
})

-- Lowercase spellings. A user command must start with a capital, so :contrepoint and :cpoint cannot be commands; they
-- are command-line abbreviations that become :Contrepoint, and only when typed as the first word of a ":" line (never in
-- a search, never later in a command, never in scripts or mappings, which do not expand abbreviations).
for _, short in ipairs({ "contrepoint", "cpoint" }) do
  vim.keymap.set("ca", short, function()
    if vim.fn.getcmdtype() == ":" and vim.fn.getcmdline():match("^%s*" .. short .. "$") then
      return "Contrepoint"
    end
    return short
  end, { expr = true, desc = "Contrepoint: :" .. short .. " is :Contrepoint" })
end
