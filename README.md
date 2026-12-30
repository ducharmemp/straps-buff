# straps-buff

The agent opens and operates web pages in a Chromium or Chrome browser through buff.nvim. An extension for [Straps](https://github.com/ducharmemp/straps).

```
buff_goto{ url = "https://site.test/a" }

[untrusted page] tab=b1:tab:2 url="https://site.test/a" title="Site" rows=1-6/6
heading "Welcome" level=1
[e1] textbox "Name" value="old"
[e2] combobox "Choice" value="Alpha" options=["Alpha","Beta"]
[e3] button "Save"
text "Unsaved"
[e4] link "Docs" url="/docs"
```

Use it when the agent needs to check or test a live web page, such as a web app you are building. The agent reads a page as short lines. Each element it can act on carries a ref, a short label such as `[e1]`. The agent clicks, fills and selects through those refs with `buff_act` and gets back a diff of what changed.

[buff.nvim](https://github.com/ducharmemp/buff.nvim) is the Neovim plugin that runs the browser. By default it shows the browser window. It also opens pages, tabs and logs as editable buffers named `browser://...`, so you can follow and correct what the agent does.

**Your browser requests every page the agent opens. Page text goes into the session, and Straps sends it to the session's provider like any other tool result. In straps-classifier's auto mode (straps-suite turns it on), the classifier sends the tab's URL and title and the role, name and URL of each named element to its judge for each browser call that names a tab or page element or acts on the current tab.** The browser starts with a new, empty profile, so the agent's pages carry none of your own browser's cookies or sign-ins. With the opt-in `screenshot` option, `:StrapsCaptureBrowser` sends a page image to the provider after Straps asks you to confirm the send. The browser also contacts Google services on its own at startup, before the agent opens a page. In one headless 30-second start of Chromium 156.0.8078.47 with buff.nvim's arguments, it reached Google's time, account, update, component download, model list, spell-check and search (`www.google.com`) servers. Usage charges may apply; page text and images count as input tokens on your provider's requests. See `:help straps-buff-data`.

## Requirements

- Neovim 0.11 or 0.12 (the versions tested), built with LuaJIT; `:lua print(jit ~= nil)` prints `true` on such a build.
- Straps.
- buff.nvim at revision `f1bdd8eb5930eade7de888ae3431eafd0ad126b7`.
- Chromium or Chrome, with its sandbox on: do not start it with `--no-sandbox`.

## Install

Included in [straps-suite](https://github.com/ducharmemp/straps-suite) as `extensions.buff`.

Try it: `nix run github:ducharmemp/straps-buff#trynix`. `trynix` is a flake package that starts Neovim with Straps, buff.nvim and this extension configured. It runs the browser headless, so no window opens, and it needs Chromium or Chrome already installed. Inside it, run `:StrapsLogin` to enter an Anthropic API key, then `:Straps` to open a session.

## Quick start

In a Straps session, run `:StrapsAuto browser` to grant the browser tools, then ask the agent to open a page, for example "Open https://neovim.io and find the link to the user manual". The agent calls `buff_goto`, which starts the browser and returns the page as above.

Without the grant, each browser call asks for confirmation. Some browser tools need a grant other than `browser`; `:help straps-buff-tools` lists each tool and its category.

When buff.nvim cannot find Chromium or Chrome (on `PATH`, or on macOS as an installed application), set `BUFF_CHROME` or buff.nvim's `chrome` option to the executable path.

## Standalone install

lazy.nvim:

```lua
{
  'ducharmemp/straps-buff',
  lazy = false,
  dependencies = {
    'ducharmemp/straps',
    { 'ducharmemp/buff.nvim', commit = 'f1bdd8eb5930eade7de888ae3431eafd0ad126b7', main = 'buff', opts = {} },
  },
  main = 'straps-buff',
  opts = {},
}
```

Keep your Straps spec with its `setup()` call; lazy.nvim runs it before this extension's setup.

vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({
  'https://github.com/ducharmemp/straps',
  { src = 'https://github.com/ducharmemp/buff.nvim', version = 'f1bdd8eb5930eade7de888ae3431eafd0ad126b7' },
  'https://github.com/ducharmemp/straps-buff',
})
require('straps').setup()
require('buff').setup()
require('straps-buff').setup()
```

Nixvim: the straps-buff module installs only this extension and imports neither Straps nor buff.nvim, so import all three. Flake inputs:

```nix
{
  inputs.straps.url = "github:ducharmemp/straps";
  inputs.buff.url = "github:ducharmemp/buff.nvim/f1bdd8eb5930eade7de888ae3431eafd0ad126b7";
  inputs.straps-buff.url = "github:ducharmemp/straps-buff";
}
```

Nixvim configuration:

```nix
{
  imports = [
    inputs.straps.nixvimModules.default
    inputs.buff.nixvimModules.default
    inputs.straps-buff.nixvimModules.default
  ];
  plugins.straps.enable = true;
  plugins.buff.enable = true;
  plugins.straps-buff.enable = true;
}
```

## Configuration

straps-buff has one option, `screenshot` (default off), which adds the `buff_screenshot` tool and `:StrapsCaptureBrowser`. It needs a newer buff.nvim revision than the pinned one; `:help straps-buff-screenshot` names the feature it must provide. Browser settings such as `headless` and `chrome` belong to buff.nvim. See `:help straps-buff` for the tool arguments, responses and limits.

## Documentation

`:help straps-buff` covers the tools, their arguments, admission, configuration, data and limits. `:checkhealth straps-buff` checks the buff.nvim API version and tool registration without starting a browser. [DESIGN.md](DESIGN.md) describes the implementation boundary.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).
