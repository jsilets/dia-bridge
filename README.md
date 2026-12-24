# dia-bridge

dia-bridge lets local agents (Claude Code, Codex, Gemini, any MCP or CLI client) control the Dia browser. Agents work in background tabs and in Dia's sidebar while you keep working in Dia or in another app.

Status: early. The tab, page and handoff tools pass tests against a fake extension. The sidebar tools (nested groups, group icons) are not yet tested in Dia.

## Rules every feature must pass

- Nothing comes to the front. No Dia window jumps above the app you are using. The one exception is a handoff: when an agent needs you, it may bring its tab to the front. Any other jump is a bug. Find its cause and write it down under "What we measured".
- No real mouse clicks. The cursor never moves.
- It works while you are in Dia, and it does not take your text cursor.
- No Dia restart for an agent action. A restart is allowed only to install or update the tweak.

## Parts

| Part | What it does |
|---|---|
| `extension/` | An MV3 extension. It controls tabs, groups and windows, and it uses `chrome.debugger` (CDP) for background input, screenshots and the accessibility tree. |
| `server/daemon.ts` | One daemon. It listens on `127.0.0.1:8765/ws` for the extension (only `chrome-extension://` origins) and on `daemon.sock` (mode 0600) for clients. |
| `server/mcp.ts` | An MCP stdio server. It starts the daemon when it is not running. |
| `server/cli.ts` | The `dia-bridge` CLI. Each tool is a subcommand. |
| `tweak/AgentHost/` | A local [DiaTweaks](https://github.com/JaceThings/DiaTweaks) tweak that runs inside Dia. It listens on `~/Library/Application Support/dia-bridge/host.sock` and loads the core. It also catches a group's menu before Dia shows it. |
| `core/` | The sidebar commands (rows, menus, nest, icon). AgentHost loads them as a dylib. `scripts/build-core` builds a new core and loads it into the running Dia, with no relaunch. |
| `tools/` | Swift helpers from the research: background clicks, Accessibility presses, window order checks. |

## What we measured

- A Dia menu on screen always brings Dia's window to the front. This is AppKit behavior: a plain test app does the same. A menu item run from code shows no menu.
- Popovers, such as the icon picker, do not bring the window to the front.
- Dia's sidebar ignores background left clicks. It accepts a background right-click on a group header.
- Dia 1.63 draws the sidebar as one flat collection view. An open group is one tall cell, and its tabs are cells laid over it. Only rows on screen have views.
- Dia builds a group's menu in `rightMouseDown:` and shows it at once. A tab row's `rightMouseDown:` shows a real menu through AppKit's own path, so the core never sends one to a tab row.
- A menu item holds its menu weakly. The menu must stay alive while the item runs, or the run does nothing.
- `chrome.tabGroups` is flat. It cannot nest groups or set an icon ("Unexpected property: 'icon'").

## Set up

Needs [Bun](https://bun.sh).

```sh
bun install
```

Load `extension/` in Dia (Extensions, Developer mode, Load unpacked). Or install the tweak below: AgentHost then loads the extension in every Dia profile.

Add the MCP server to your agent:

```sh
claude mcp add dia-bridge -- bun /path/to/dia-bridge/server/mcp.ts
codex mcp add dia-bridge -- bun /path/to/dia-bridge/server/mcp.ts
gemini mcp add dia-bridge bun /path/to/dia-bridge/server/mcp.ts
```

The agent's name comes from the MCP client. Set `DIA_BRIDGE_AGENT` to change it. Each agent gets its own group, for example "Claude · working".

Or use the CLI:

```sh
bun server/cli.ts tools
bun server/cli.ts tab_open --url https://example.com
bun server/cli.ts snapshot --tabId 123
bun server/cli.ts click --tabId 123 --ref e5
```

## Tools

| Tool | What it does |
|---|---|
| `status` | Shows if the extension and AgentHost are connected, and if you stopped agents. |
| `tabs_list`, `groups_list` | List tabs and groups. |
| `tab_open` | Opens a background tab in the agent's group. |
| `space_tabs`, `open_in_space` | List the tabs of every space by Dia tab id, and get a `tabId` for one in any space. You stay in your space. |
| `work_on_tab`, `finish` | Mark one of your tabs as in use, then put it back where it was. In your group, the agent makes a nested group. It never edits your group. |
| `navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `read_text`, `evaluate`, `wait_for`, `screenshot` | Read and use a page by element refs (`e5`), in a background tab. |
| `handoff`, `handoff_wait` | Ask you to do a step only you can do (CAPTCHA, 2FA). |
| `sidebar`, `sidebar_menu`, `group_icon` | Sidebar control through AgentHost. |

The MCP server and the CLI start the daemon when it is not running. To keep it running at login, run `scripts/install-launchd`. If the repo sits under `~/Documents`, macOS can ask once for Documents access for `bun`.

## Stop button

Dia shows a debug bar while an agent works. Click **OK** on it to stop all agents. Agents stay stopped until you run `bun server/cli.ts resume`.

## Test

```sh
bun test
```

### Spaces and tab identity

- Dia's scripting model lists every tab in every space with a stable id. In-process, the tweak reads it through `NSApp.appleScriptWindows`, `appleScriptProfiles` and `appleScriptTabs`. The extension sees only loaded tabs: 8 of 135 in one test.
- An agent can read and click a loaded tab in another space while the user stays in their own space.
- The scripting `move` command moves a tab to another space without a space switch. The tab gets a new id, and it is asleep afterward.
- `make new tab` in another space switches the window to that space.
- `focus` brings Dia's window to the front. Dia's own definition says so: "bringing its window forward if needed". Never use it, except for a handoff.
- Setting a sleeping tab's `URL` from a script does nothing. `execute` needs the `--enable-applescript-javascript` launch flag.
- Dia has 2 Chromium profiles here: GridLink, and Personal. The GrapeFruit and ThrillEats spaces use the Personal profile. The extension runs in both profiles.
- Each Dia window keeps its own tab list per space. A cross-window `move` fails with "Dia couldn't move the tab to the requested profile".
- A wake by a short space switch in your window does not pass. Measured: it showed the other space for about 300 ms and brought Dia to the front, also with screen updates disabled.

How `open_in_space` works:

1. `space_tabs` reads the scripting model. It gives each tab's Dia id, space and url. Titles come only when asked.
2. With `diaTabId`, the agent gets your own tab. A loaded tab is used in place, by a unique url match. A sleeping tab loads in place: Dia loads a tab only when a window shows it, so the core shows it under a still picture of your window, then shows your space and tab again. The new Chromium tab is the one that was not there before, so that match is exact.
3. With `space` and `url`, the agent makes a new tab in that space, in its "· working" group. A new tab joins the space its window shows, so the core shows that space for a moment, under the picture.
4. With `background`, the page opens in the hidden agent window instead. That window is a real Dia window, kept at alpha 0, behind all windows, and deaf to the mouse.

The picture: the daemon takes it with `screencapture -l`. When macOS cannot capture your window, the window is not on screen. The core then works without a picture, but it refuses when the window is on screen. Hooks stop Dia from raising a window or activating itself during the change. The core puts the view back by itself after 5 s.

Measured on 2026-12-23, with the display asleep: a sleeping Personal tab loaded in place while the window showed GridLink, and the agent read it (9904 characters, 250 refs). A new tab opened in Personal, in the agent's group. The window stayed on GridLink and the same tab. The look of the picture on a live screen is not measured yet.

Pinned tabs and favorites belong to the space and show in every window. Everyday tabs belong to one window. Dia's tab menu item "Pin" makes a favorite.

The agent window and a relaunch: Dia restores the agent window at relaunch as a plain visible window. The core keeps the window's identifier in `agent-window.txt`, hides that window when it loads, and closes it before Dia quits.

An unencodable reply (an `NSUUID`, an `ArcSessionID`) once crashed Dia, because `NSJSONSerialization` throws and Dia aborts on an uncaught exception. The core now converts every reply to plain JSON. The host checks the reply too, from host 0.5.

## Install the tweak

DiaTweaks must be installed first, from source at a commit you reviewed.

```sh
scripts/install-tweak   # copies the tweak and the extension, builds the tweak; then relaunch Dia
```

The script copies the tweak. It does not link it. A link into `~/Documents` makes Dia wait at launch on a hidden macOS privacy prompt.
