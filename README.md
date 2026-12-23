# dia-bridge

dia-bridge lets local agents (Claude Code, Codex, Gemini, any MCP or CLI client) control the Dia browser. Agents work in background tabs and in Dia's sidebar while you keep working in Dia or in another app.

Status: early. The parts below are proven one at a time. The MCP server and the CLI do not exist yet.

## Rules every feature must pass

- Nothing comes to the front. No Dia window jumps above the app you are using.
- No real mouse clicks. The cursor never moves.
- It works while you are in Dia, and it does not take your text cursor.
- No Dia restart for an agent action. A restart is allowed only to install or update the tweak.

## Parts

| Part | What it does |
|---|---|
| `extension/` | An MV3 extension. It controls tabs, groups and windows, and it uses `chrome.debugger` (CDP) for background input, screenshots and the accessibility tree. |
| `server/` | A Bun bridge on `127.0.0.1:8765`. The extension connects to `/ws`. Clients post `{cmd, arg}` to `/rpc`. |
| `tweak/AgentHost/` | A local [DiaTweaks](https://github.com/JaceThings/DiaTweaks) tweak that runs inside Dia. It runs sidebar menu items (group icon, nested group, Separate Tabs, color, Move to) from code without showing a menu. It listens on `~/Library/Application Support/dia-bridge/host.sock`. |
| `tools/` | Swift helpers from the research: background clicks, Accessibility presses, window order checks. |

## What we measured

- A Dia menu on screen always brings Dia's window to the front. This is AppKit behavior: a plain test app does the same. A menu item run from code shows no menu.
- Popovers, such as the icon picker, do not bring the window to the front.
- Dia's sidebar ignores background left clicks. It accepts a background right-click on a group header.
- `chrome.tabGroups` is flat. It cannot nest groups or set an icon ("Unexpected property: 'icon'").

## Install the tweak

DiaTweaks must be installed first, from source at a commit you reviewed.

```sh
scripts/install-tweak   # copies the tweak and builds it; then relaunch Dia
```

The script copies the tweak. It does not link it. A link into `~/Documents` makes Dia wait at launch on a hidden macOS privacy prompt.
