-- The window title marker, and editor/reveal: bringing this Neovim's own tab or pane forward in its terminal.
local config = require("contrepoint.config")
local log = require("contrepoint.log")

local M = {}

-- Neovim's own title when 'titlestring' is empty, so the marker can follow it.
local DEFAULT_TITLE = "%t%( %M%)%( (%{expand(\"%:~:h\")})%)%a - Nvim"

M.saved = nil ---@type { title: boolean, titlestring: string }|nil
M.marker = nil

local function escape(s)
  return (s:gsub("%%", "%%%%"))
end

--- Appends the marker to the title (keeping the user's titlestring) while connected.
function M.set_title(marker)
  if not config.options.set_title or not marker then
    return
  end
  if M.marker == marker then
    return
  end
  M.clear_title()
  M.saved = { title = vim.o.title, titlestring = vim.o.titlestring }
  local base = vim.o.titlestring
  if base == "" then
    base = DEFAULT_TITLE
  end
  vim.o.title = true
  vim.o.titlestring = base .. " " .. escape(marker)
  M.marker = marker
end

--- Restores the title as it was before the marker.
function M.clear_title()
  if not M.saved then
    return
  end
  -- Only restore when nobody changed the title meanwhile.
  if M.marker and vim.o.titlestring:sub(-#escape(M.marker)) == escape(M.marker) then
    vim.o.titlestring = M.saved.titlestring
    vim.o.title = M.saved.title
  end
  M.saved = nil
  M.marker = nil
end

--- Where this Neovim runs, as far as reveal is concerned: "tmux", "wezterm", "kitty", "iterm2",
--- "windows-terminal" or nil.
function M.detect(env)
  env = env or vim.env
  if env.TMUX and env.TMUX ~= "" and env.TMUX_PANE and env.TMUX_PANE ~= "" then
    return "tmux"
  end
  if env.WEZTERM_PANE and env.WEZTERM_PANE ~= "" then
    return "wezterm"
  end
  if env.KITTY_WINDOW_ID and env.KITTY_WINDOW_ID ~= "" and env.KITTY_LISTEN_ON and env.KITTY_LISTEN_ON ~= "" then
    return "kitty"
  end
  if env.ITERM_SESSION_ID and env.ITERM_SESSION_ID ~= "" then
    return "iterm2"
  end
  if env.WT_SESSION and env.WT_SESSION ~= "" then
    return "windows-terminal"
  end
  return nil
end

local ITERM_SCRIPT = {
  "on run argv",
  "set target to item 1 of argv",
  'tell application "iTerm2"',
  "repeat with w in windows",
  "repeat with t in tabs of w",
  "repeat with s in sessions of t",
  "if unique id of s is target then",
  "select w",
  "tell t to select",
  "tell s to select",
  "activate",
  'return "ok"',
  "end if",
  "end repeat",
  "end repeat",
  "end repeat",
  "end tell",
  'return "missing"',
  "end run",
}

--- The commands to run, in order. Each: { cmd = argv, required = bool, ok_stdout = pattern|nil }.
function M.plan(kind, env)
  env = env or vim.env
  if kind == "tmux" then
    local pane = env.TMUX_PANE
    return {
      { cmd = { "tmux", "select-window", "-t", pane }, required = true },
      { cmd = { "tmux", "select-pane", "-t", pane }, required = true },
      -- When the user's client shows another session, switch it; harmless (or failing) otherwise.
      { cmd = { "tmux", "switch-client", "-t", pane }, required = false },
    }
  elseif kind == "wezterm" then
    return { { cmd = { "wezterm", "cli", "activate-pane", "--pane-id", env.WEZTERM_PANE }, required = true } }
  elseif kind == "kitty" then
    return { { cmd = { "kitty", "@", "--to", env.KITTY_LISTEN_ON, "focus-window", "--match", "id:" .. env.KITTY_WINDOW_ID },
      required = true } }
  elseif kind == "iterm2" then
    local id = env.ITERM_SESSION_ID:match(":(.+)$") or env.ITERM_SESSION_ID
    local cmd = { "osascript" }
    for _, l in ipairs(ITERM_SCRIPT) do
      vim.list_extend(cmd, { "-e", l })
    end
    cmd[#cmd + 1] = id
    return { { cmd = cmd, required = true, ok_stdout = "ok" } }
  end
  return nil
end

--- Brings this Neovim's tab or pane forward; `cb(bool)` runs on the main loop before `deadline_ms` has passed.
function M.reveal(deadline_ms, cb)
  deadline_ms = tonumber(deadline_ms) or 2000
  local kind = M.detect()
  local steps = M.plan(kind)
  if not steps then
    cb(false)
    return
  end
  local start = vim.uv.now()
  local finished = false
  local timer = vim.uv.new_timer()
  local function finish(ok)
    if finished then
      return
    end
    finished = true
    if timer and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    cb(ok)
  end
  timer:start(math.max(deadline_ms - 20, 1), 0, function()
    vim.schedule(function()
      finish(false)
    end)
  end)

  local result = true
  local i = 0
  local function next_step()
    if finished then
      return
    end
    i = i + 1
    local step = steps[i]
    if not step then
      finish(result)
      return
    end
    local left = deadline_ms - (vim.uv.now() - start) - 20
    if left <= 0 then
      finish(false)
      return
    end
    if vim.fn.executable(step.cmd[1]) ~= 1 then
      if step.required then
        result = false
        finish(false)
      else
        next_step()
      end
      return
    end
    local ok = pcall(vim.system, step.cmd, { text = true, timeout = left }, function(res)
      vim.schedule(function()
        local good = res.code == 0
        if good and step.ok_stdout then
          good = (res.stdout or ""):find(step.ok_stdout, 1, true) ~= nil
        end
        if not good then
          log.debug("reveal: %s failed (%s): %s", step.cmd[1], tostring(res.code), (res.stderr or ""):sub(1, 200))
          if step.required then
            result = false
          end
        end
        if not good and step.required then
          finish(false)
        else
          next_step()
        end
      end)
    end)
    if not ok then
      if step.required then
        finish(false)
      else
        next_step()
      end
    end
  end
  next_step()
end

return M
