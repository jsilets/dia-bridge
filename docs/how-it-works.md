# How it works

## Parts

| Part | What it does |
|---|---|
| `extension/` | An MV3 extension. It controls tabs, groups and windows, and it uses `chrome.debugger` (CDP) for background input, screenshots and the accessibility tree. |
| `server/daemon.ts` | One daemon. It listens on `127.0.0.1:8765/ws` for the extension (only `chrome-extension://` origins) and on `daemon.sock` (mode 0600) for clients. |
| `server/mcp.ts` | An MCP stdio server. It starts the daemon when it is not running. |
| `server/cli.ts` | The `dia-browser-use` CLI. Each tool is a subcommand. |
| `tweak/AgentHost/` | A local [DiaTweaks](https://github.com/JaceThings/DiaTweaks) tweak that runs inside Dia. It listens on `~/Library/Application Support/dia-browser-use/host.sock` and loads the core. It also catches a group's menu before Dia shows it. |
| `core/` | The sidebar commands (rows, menus, nest, icon). AgentHost loads them as a dylib. `scripts/build-core` builds a new core and loads it into the running Dia, with no relaunch (for quick tests). |
| `tools/` | Swift helpers from the research: background clicks, Accessibility presses, window order checks. |

## Rules every feature must pass

- Nothing comes to the front. No Dia window jumps above the app you are using. The one exception is a handoff: when an agent needs you, it may bring its tab to the front. Any other jump is a bug. Find its cause and write it down under "What we measured".
- No real mouse clicks. The cursor never moves.
- It works while you are in Dia, and it does not take your text cursor.
- No Dia restart for an agent action. A restart is allowed only to install or update the tweak.

## Tools

| Tool | What it does |
|---|---|
| `status` | Shows if the extension and AgentHost are connected, and if you stopped agents. |
| `tabs_list`, `groups_list` | List tabs and groups. |
| `tab_open` | Opens a background tab in the agent's group. |
| `space_tabs`, `open_in_space` | List the tabs of every space by Dia tab id, and get a `tabId` for one in any space. You stay in your space. |
| `work_on_tab`, `finish` | Mark one of your tabs as in use, then put it back where it was. In your group, the agent makes a nested group. It never edits your group. |
| `navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `read_text`, `evaluate`, `wait_for`, `screenshot` | Read and use a page by element refs (`e5`), in a background tab. |
| `read_network`, `read_console` | List the network requests and the console messages of a tab the agent works on. The daemon keeps the newest 300 of each for a tab. It keeps no request headers and no request bodies. The console turns on at the first `read_console`, and Dia then also sends the messages it kept from before. |
| `handoff`, `handoff_wait` | Ask you to do a step only you can do (CAPTCHA, 2FA). |
| `sidebar`, `sidebar_menu`, `group_icon`, `group_icon_names` | Sidebar control through AgentHost, for a tab given by `tabId`. `group_icon_names` lists the icon names that `group_icon` accepts. |

The MCP server and the CLI start the daemon when it is not running. `scripts/install` keeps it running at login, through `scripts/install-launchd`. The script bundles the daemon into one file, `daemon.js` in Application Support, and launchd runs that file. launchd does not run the repo itself: a launchd job that reads `~/Documents` waits on a macOS privacy prompt, and the daemon never starts. Run `scripts/install` again after you change `server/`. Doctor warns when the daemon runs an older build.

## The toolbar icon

The dia-browser-use icon in Dia's toolbar has two states:

| State | Icon |
|---|---|
| Standby: no agent holds a tab | Dia's app icon with Dia's agent hand, in grey. |
| In use: at least one agent holds a tab | The same icon in color. |

The icon shows no count, no animation and no badge. Each agent tab row shows what its agent does. The daemon sends the state to the extension when it changes. The icon uses Dia's own image assets. Dia shows pinned extension icons only on web pages, not on the home page.

## Take over and Stop

Click the dia-browser-use icon to see every tab that an agent holds. Each row shows the tab, the agent, and the agent's line. Each row has two buttons:

| Button | What it does |
|---|---|
| Take over | The agent loses the tab, and Dia shows the tab to you. Dia can switch to the tab's space. A tab in the hidden agent window first moves to the end of its space, with the page as it is. |
| Stop | The agent loses the tab, and the tab stays where it is. A tab in the hidden agent window closes, because you cannot see it. |

After either button, every agent call on that tab fails. The error tells the agent to ask you in its chat what to do next. `finish` on that tab does nothing. The list talks to the daemon through the extension's own socket, so a web page cannot send these actions.

## Agent marks on agent groups

A group named "Claude", "Codex", "GPT" or "Gemini" shows that agent's mark in place of its icon. The core trims the transparent margin of each asset, so the mark fills the icon box like Dia's own icons. The marks are Dia's own image assets: the Claude and Gemini marks keep their colors, and the OpenAI mark (Codex, GPT) takes the group's tint. The core draws the mark in each group header and draws it again whenever Dia lays out the group. A group with another name keeps Dia's own icon.

## The line under the tab title

Every agent tab has one short line that says what the agent does there. Each action sets it:

| Action | Line |
|---|---|
| `navigate` | Opening example.com |
| `snapshot` | Reading example.com |
| `click` | Clicking "Form Authentication" |
| `type` | Typing in "Username" |
| any action with `intent` | the agent's own words, such as "Checking the vendor portal" |
| a step for the user | Needs your password |

The agent can pass `intent` on `navigate`, `snapshot`, `click` and `type`. Without it, dia-browser-use writes the line from the action, so the line never goes stale. `status` returns the lines, and Dia shows each one as the second line of the agent's tab row. Dia builds that line only from its own sources and clears it when it redraws the row, so the core keeps the wanted line per tab and sets it again within half a second (`rowline`). A line for a row that is not drawn (another space) stays for 10 minutes. `finish` and 2 minutes without an action clear it.

## Dia's own agent signals on the tab row

Dia has built-in agent signals on tab rows, made for its own agents. dia-browser-use turns them on for any agent:

| When | Row shows |
|---|---|
| The agent acts in the tab | a hand cursor |
| The agent holds the tab between actions (from 2.5 s after its last action, for up to 2 minutes) | a "•••" pill |
| The tab needs the user | a blue dot and an italic line, such as "Needs your password" |
| The agent finishes the tab (`finish`) | a blue check, until the agent works on the tab again, the tab closes, or the user removes the agent group |

The core command `agentstatus` writes these values in `TabUI.TabStatusController`, the place where Dia computes the row. It finds field offsets at run time from Swift metadata. If a Dia update renames those types, it returns an error and writes nothing. The daemon finds the row by Dia's own tab id, so a changing page title does not lose it.

No signal goes away because the user looked at the tab. Dia clears the done check when the user opens the tab (its unread logic), so the daemon sends each signal with `keep`. The core then keeps the wanted signals per Dia tab id and checks the row twice a second. It reads the row's fields and writes the signals again only when they differ. Dia also draws no done check on the selected row. While the done check is wanted, the core turns off the row's own `isTabSelected` flag. That flag only picks the check and the title fade; the selection highlight and Dia's selection do not change. A kept entry ends when every signal is off or the tab closes. With `endWithGroup`, it also ends when the row leaves its group, because Dia sends no `tabGroups.onRemoved` event. The core command `keptsignals` lists the entries.

## The agent's hand on the page

When an agent clicks or types, Dia's agent hand flies to the element first. `click` and `type` send the core command `pagecursor` with the element's center (from `DOM.getBoxModel`, in CSS pixels). They wait for the flight, at most 600 ms, and then send the input. A click plays Dia's "Pressing" frames, and typing plays the "Typing" frames. `finish` hides the hand. The core also hides it after 8 s without a call. This is only a picture: the real mouse pointer does not move, and the hand takes no clicks (its `hitTest:` returns nil).

| `pagecursor` field | Meaning |
|---|---|
| `tab` | Dia's tab id |
| `x`, `y` | The target point in the page, in CSS pixels from the top left of the web view |
| `action` | `move`, `click`, `type` or `hide` |

The reply is `{shown, flight}`. `flight` is the flight time in seconds. `shown` is false when no window shows that tab. The core then keeps the target and draws the hand when the user opens the tab.

Dia draws its own hand with `ContentPane.BrowserUseWebCursorView`, which a `ContentPaneBrowserUsePresentation` owns for its own browser-use sessions. That view cannot be made from outside: `-[BrowserUseWebCursorView initWithFrame:]` traps (`EXC_BREAKPOINT`, measured in the lab). Its state (`BrowserUse.BrowserUseCursorState`) lives in Swift values that Dia's stripped binary gives no entry for. So the core draws a view of its own above the web view, with Dia's artwork from `BoostBrowser_SharedAssets.bundle` (`BrowserUseHand/Pointing`, `Pressing`, `Typing`). The hand flies on a gentle arc, like Dia's own cursor.

The page zoom is not taken into account: at a zoom other than 100%, the hand lands off the element.

## Needs you

dia-browser-use decides when a tab needs the user. The agent does not have to remember to ask. After `navigate`, `click`, and `type` with `submit`, the daemon checks the page for a password field, a one-time code field, card fields, or a captcha. When it finds one:

- The tab's line changes to "Needs your password" (or code, card details, captcha), and it stays until the step is done.
- macOS shows a notification.
- The action returns `needsUser`, and every later action on that tab fails with the same message. The message tells the agent to say in its chat what it needs, then to call `wait_for_user`.
- `type` never types into a password, one-time code, or card field.

The daemon checks the page again every 1.5 seconds. When the step is gone, the line changes to "Continuing", and `wait_for_user` returns.

## No debug bar

The AgentHost tweak starts Dia with `--silent-debugger-extension-api`, so Dia shows no "started debugging this browser" bar. The toolbar icon, the agent groups and the tab rows show agent work instead. The tweak also adds `--enable-applescript-javascript`. Relaunch Dia once after `scripts/install` to apply both flags.

Do not reload the extension with `chrome.runtime.reload()`. Dia then treats it as a plain unpacked extension and turns it off, because developer mode is off. Relaunch Dia to load new extension files.
