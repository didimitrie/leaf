# Browser

**Open Browser** (or `leaf browser [url]`) launches [Terminal Browser](https://terminal-browser.com/) when it's installed. The Rex action opens it beside the focused pane. From the shell, Leaf opens it in the current pane. Terminal Browser has Chromium tabs, DevTools and page actions through `terminal-browser action`.

Leaf offers to install Terminal Browser after an interactive install or upgrade. If you decline, Leaf remembers your choice and shows `leaf browser setup` so you can ask again. When Terminal Browser is installed, Leaf skips the prompt and shows `leaf browser` to open it. If the installer can't ask, Leaf offers on the first interactive browser launch.

In a Rex pane opened by `leaf browser`, press `ctrl+g`, click the React Grab icon, or choose **Send to agent** from the page menu. Hover to see the outline, then select an element. Leaf opens a question box at the bottom of the browser pane. Press Enter to send the question and element context to the agent chosen under **Leaf: Choose Agent…**, or Esc to cancel.

`leaf open --browser report.pdf` opens a local file in the browser, keeping its page layout. To open every local PDF or HTML file this way, set `pdf = "browser"` or `html = "browser"` under `[reader]` in `config.toml`, and `leaf open --reader <file>` reads one in the reader again. See [Reading](reading.md).

On macOS 13+, `leaf browser --webkit [url]` opens Leaf's built-in browser. Leaf also uses WebKit when Terminal Browser is missing. Its start page lists local dev servers. The browser runs off screen and the terminal draws it with Kitty graphics, bar, dialogs and all. It shows on iPhone and iPad in Rex too, and stays put through Mission Control and session switches. Only rows of the pane the terminal hasn't seen are sent, so a scroll sends the rows that come into view. It also works in Ghostty, kitty and WezTerm, outside tmux.

In WebKit, click, scroll, type and paste as in Safari. Its `cmd` shortcuts work when the terminal passes `cmd` on: `cmd+l` address, `cmd+r` reload, `cmd+[` and `cmd+]` back and forward, `cmd+f` find, `cmd+=`, `cmd+-` and `cmd+0` zoom, `shift+cmd+c` point, `cmd+w` close. For the `cmd` keys a terminal keeps for itself, and terminals that don't report `cmd`:

| Key | Does |
| --- | --- |
| `ctrl+l` | type an address, `localhost:3000` or search words |
| `ctrl+r` | reload |
| `alt+left`, `alt+right` | back, forward |
| `ctrl+f` | find on the page |
| `alt+p` | point at part of the page to ask your agent about it |
| `alt+a`, `alt+c`, `alt+x`, `alt+z` | select all, copy, cut, undo |
| `alt+=`, `alt+-`, `alt+0` | zoom |
| `ctrl+q`, `ctrl+c` | close |

Change these under `[keys.browser]`. Copying puts the text on the clipboard of the device you're on, phone included. `<select>` menus and right-click menus open as lists over the page. A page's alerts, confirmations and prompts, and its requests to upload files, open as dialogs in the pane; uploads take a path on the Mac.

To point at UI, press `alt+p` (or the pointer button in the bar). **Select** (`s`) picks elements: click one, `↑` and `↓` move to the parent and back. **Region** (`r`) picks a rectangle you drag. A card opens at the bottom: type a comment if you like and press `enter` (or the paperclip) to attach. Another click before that adds to the same pick. Attaching puts `[leaf pick ~/Library/Caches/leaf/picks/<id>.md] comment` in your agent's prompt without sending it, and pointing stays on for the next pick. `esc` stops. Send the prompt from the agent's pane. That file holds the page's title and address, then each element numbered with its name, HTML, selector and place in the viewport, and on development builds of React, Vue, Svelte and Angular the components and source files behind it. It names `<id>.png`, a screenshot with the elements outlined and numbered. Picks are removed after a day. The picker works on any page.

## Driving the browser from an agent

While a WebKit browser pane is open, `leaf browser <command>` drives it. The page gets real mouse and key events, so canvases, 3D viewers and drag-and-drop respond as they do to a person. `leaf agent setup` installs the `leaf-browser` skill, which shows coding agents how to use these.

| Command | Does |
| --- | --- |
| `leaf browser panes` | list the browser panes; `--pane KEY` picks one when there are several |
| `leaf browser info` | the page's title, address and viewport size |
| `leaf browser open URL`, `back`, `forward`, `reload` | go somewhere |
| `leaf browser snapshot [-i]` | the page as a list of elements with refs such as `@e3`; `-i` keeps only what can be acted on |
| `leaf browser screenshot [PATH]` | save a PNG of the page, WebGL and WebGPU included |
| `leaf browser console [--errors] [--since N]` | what the page logged, uncaught errors, rejected promises and WebGPU errors |
| `leaf browser eval JS` | run JavaScript in the page and print the result |
| `leaf browser click`, `dblclick`, `rightclick`, `hover TARGET` | a target is `@e3`, `x y` in CSS pixels or a CSS selector |
| `leaf browser drag A B [C…] [--button right] [--mods shift] [--duration MS]` | press, move through the points, release |
| `leaf browser mouse move X Y`, `down`, `up`, `wheel DY` | single mouse events |
| `leaf browser scroll DY [--at TARGET]` | the wheel, over a target |
| `leaf browser key CHORD…`, `type TEXT`, `fill TARGET TEXT` | the keyboard |
| `leaf browser wait --text T`, `--selector CSS`, `--js EXPR`, `--load` | wait for the page |

`--mods shift,alt,ctrl,cmd` holds modifier keys during a click, drag, scroll or mouse event. A browser pane Rex isn't showing keeps working: while an agent drives it, its window stays up off screen.

`leaf browser --overlay [url]` opens the earlier browser instead: a native window floating over the Rex pane, on the Mac only. **Minimal Address Bar** in the palette hides its address strip.

A blank WebKit pane? Run it with a log and attach the file to an issue. Use `LEAF_BROWSER_LOG=/tmp/leaf-browser.log leaf browser --webkit https://example.com`. The log records what Leaf found out about the terminal, the size it asked for, how the page was captured, and which frames were sent and drawn. Runs are appended to the same file.
