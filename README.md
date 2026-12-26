# contrepoint.nvim

Neovim plugin for Contrepoint. It connects Neovim to the Contrepoint app, so the app can read
your buffers, open and select code, apply its changes as single undo steps, show diffs and follow your edits. All of
the logic runs in the app; the plugin only answers the app's editor protocol.

Requires Neovim 0.10 or later and the Contrepoint app. No other dependencies.

**Beta.** Used daily on Windows and from WSL; on Linux and macOS it is checked by CI only. Report problems in the
[issues](https://github.com/drealform/contrepoint.nvim/issues).

> Needs Contrepoint 1.0.3 or later: on Windows the plugin does not answer earlier apps.

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "drealform/contrepoint.nvim", version = "*", opts = {} }
```

With Neovim's built-in `vim.pack` (Neovim 0.12):

```lua
vim.pack.add({ { src = "https://github.com/drealform/contrepoint.nvim", version = vim.version.range("*") } })
require("contrepoint").setup({})
```

Any other plugin manager works the same way: install the repository and call `require("contrepoint").setup()`.

### The app

The app has no installer of its own. Get it one of these ways:

- **`:Contrepoint install`** downloads it from the newest release of [drealform/contrepoint](https://github.com/drealform/contrepoint/releases):
  the cross-platform (Godot) build for your system, or on Windows the WPF build with `app_build = "wpf"`. It says which
  version and how big before it downloads, checks the file's SHA-256 against the release's manifest, and unpacks it
  into the folder every editor shares, `%LOCALAPPDATA%\Contrepoint\app` on Windows (and from WSL, which gets the
  Windows app), `~/.local/share/Contrepoint/app` on Linux and `~/Library/Application Support/Contrepoint/app` on
  macOS. It needs `curl` and `tar`, which Windows 10+, macOS and Linux ship with.
- The VS Code or Visual Studio extension's download: the plugin finds it on its own.
- A build of your own, or a release zip unpacked by hand: set `app_path`.

Then `:Contrepoint connect` starts the app and connects. A running app is used as it is.

### Updating

- The plugin: your plugin manager's update (`:Lazy update`, `vim.pack.update()`).
- The app: run `:Contrepoint install` again. A newer release goes beside the installed one, and the next start uses it;
  the one before it stays, and older versions are then removed (from the editors' old folders too), except one whose
  app is still running. Nothing checks for updates on its own.
- When the app and the plugin speak different versions of their protocol, connecting says which one to update. On
  Windows the plugin does not answer an app older than itself (it sends no pipe token): it says once to update or
  restart the app.

## Use

| Command | What it does |
|---|---|
| `:Contrepoint connect` | Connects to the app (starting it when it is installed and not running); when already connected, asks the app to attach to this Neovim |
| `:Contrepoint focus` | Brings the app forward (connecting, and starting it, first when needed) |
| `:Contrepoint install` | Downloads the app from the newest release (asks first) |
| `:Contrepoint disconnect` | Ends the session; the app hears that Neovim left (no *Connection lost*) and waits for an editor |
| `:Contrepoint status` | Shows the connection |
| `:Contrepoint log` | Shows the plugin's log |

Nothing connects until you run `:Contrepoint connect`, which starts the app when it is installed and not running. With `auto_connect = true` the plugin also connects on startup when the app is already running (it never starts the app on its own).

`:contrepoint` and `:cpoint` work too, in lower case: typed as the first word of a command line they become
`:Contrepoint` (Neovim commands must start with a capital, so these are command-line abbreviations; searches and the
rest of a command are left alone). Any unambiguous start such as `:Contr` works as well.

`:checkhealth contrepoint` checks the connection, the app it would start, the language servers, the trash tool and the
terminal.

### The project folder

The app maps, plans in and changes files in one folder: Neovim's current folder (`:cd`, or the tab's `:tcd`), or the git
root above it. Start Neovim in your project, or `:cd` into it (project plugins such as vim-rooter do that for you).

Your home folder or a drive root is never used. Started there (`nvim C:\src\app\main.ts` from your home folder), the
project comes from the current file: its language server's root, else the nearest `.git` or project file
(`package.json`, `Cargo.toml`, `go.mod`, `*.sln`, ...); with neither, connecting refuses and asks you to `:cd` into
your project. `root` in `setup()` picks the folder yourself. A `:cd` to another project while connected reconnects, and
the app asks before it switches.

## Options

```lua
require("contrepoint").setup({
  auto_connect = false,       -- true: also connect on startup when the app is running (never starts it)
  app_path = nil,             -- the app's executable; when nil, the newest one :Contrepoint install (or an editor) put in place
  app_build = "godot",        -- what :Contrepoint install downloads: "godot", or "wpf" (Windows only); "terminal"
                              -- starts the terminal program that comes with the app (1.1.0 on), in a split
  start_app = true,           -- :Contrepoint connect starts the app when it is not running
  pipe_name = "ContrepointEditor",
  set_title = true,           -- keep a workspace marker in the terminal title, so the app finds this window
  wsl = "auto",               -- "auto" | "on" | "off": WSL mode, see below
  log_level = vim.log.levels.WARN,
  keys = { paste = "p", save = ":w", delete = "d" }, -- named in the app's hints; false: the app's OS keys
  root = nil,                 -- the project folder, or a function returning it (nil: Neovim's folder, see above)
})
```

Highlights of the change the app has armed use `ContrepointChange` and `ContrepointDelete` (linked to `DiffChange` and
`DiffDelete`; override them in your colorscheme).

## Language servers

Symbols, references and declaration files come from the language servers attached to your buffers (`vim.lsp`). For
C#, the app has its own symbols; references need a server such as
[roslyn.nvim](https://github.com/seblyng/roslyn.nvim). Without a server those requests come back unresolved, which the
app handles. `:checkhealth contrepoint` lists the buffers without one.

## WSL

Neovim inside WSL works with the app on Windows: on `:Contrepoint connect` the plugin listens on `127.0.0.1` and leaves a small discovery file in
your Windows profile (`%LOCALAPPDATA%\Contrepoint\wsl`); the app finds it and connects with the random token it holds.
This needs WSL's localhost forwarding, which is on by default (NAT or mirrored networking). Machines where it is turned
off or blocked by a firewall policy are not supported.

## Deleting files

When the app deletes a file, the plugin closes its buffer and moves the file to the system's trash (the Recycle Bin on
Windows, the Trash on macOS, `gio trash`, `trash-put` or KDE's `kioclient` on Linux). It never deletes for good: with no
trash tool, the delete fails and the file stays.

## License

MIT (`LICENSE`). The Contrepoint app has its own license.

## Tests

```sh
nvim --headless -u NONE -l tests/run.lua    # unit tests
bash tests/e2e.sh                           # end to end, with tests/fake_app.py playing the app (needs python3)
```

CI runs both on Linux and macOS, and the unit tests on Windows, with the latest Neovim and with 0.10 on Linux.
