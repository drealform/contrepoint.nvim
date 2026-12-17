-- Neovim side of the end-to-end test: the plugin in WSL mode, its discovery file in a test folder.
local root = assert(vim.env.CONTREPOINT_ROOT, "CONTREPOINT_ROOT")
vim.opt.rtp:prepend(root)
vim.o.swapfile = false
vim.o.shadafile = "NONE"
vim.o.hidden = true
if not vim.env.WSL_DISTRO_NAME or vim.env.WSL_DISTRO_NAME == "" then
  vim.env.WSL_DISTRO_NAME = "Test"
end
require("contrepoint").setup({
  wsl = "on",
  wsl_discovery_dir = assert(vim.env.CONTREPOINT_DISCOVERY, "CONTREPOINT_DISCOVERY"),
  auto_connect = true,
  start_app = false,
  log_level = vim.log.levels.OFF,
})
