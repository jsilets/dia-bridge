# dia-bridge

dia-bridge lets Claude Code, Codex and any other MCP agent use your [Dia](https://www.diabrowser.com) browser. Agents fill in forms, click through flows, take screenshots and move data from one site to another. They work in your real tabs, in any space, in the background. Dia shows what each agent does in the sidebar.

https://github.com/user-attachments/assets/00f22767-347b-4bf5-8b4b-5bb555e5bdcd

- **It works in the background.** Dia never comes to the front, and the cursor never moves. You keep working in Dia or in another app.
- **It uses your own tabs, in any space.** The agent can read and act on a tab you already have open, also in a space you are not looking at. It puts the tab back when it is done.
- **Dia shows the work.** While an agent works on a tab, Dia puts the tab in a group with the agent's name, and the row says what the agent does, such as "Reading reddit.com". A check mark shows when the agent is done. A sign-in page shows "Needs your password".
- **Several agents at once.** Each agent gets its own group, so Claude Code and Codex can work side by side.
- **You stay in control.** The toolbar icon lists every tab an agent is using. Click **Take over** to go to the tab, also across spaces, or **Stop** to end the agent's work.

## Install

You need macOS on Apple silicon, [Bun](https://bun.sh), Dia in `/Applications`, and [DiaTweaks](https://github.com/JaceThings/DiaTweaks). Install DiaTweaks from source, at a commit you reviewed.

```sh
git clone https://github.com/jsilets/dia-bridge
cd dia-bridge
scripts/install --relaunch
```

The script installs the Dia tweak, the extension and a small daemon. It adds the MCP server to Claude Code and Codex. Then it relaunches Dia in the background. You can run it again at any time.

Check the install:

```sh
bun server/cli.ts doctor
```

<details>
<summary>Add the MCP server to another client</summary>

```sh
claude mcp add --scope user dia-bridge -- bun /path/to/dia-bridge/server/mcp.ts
codex mcp add dia-bridge -- bun /path/to/dia-bridge/server/mcp.ts
gemini mcp add dia-bridge bun /path/to/dia-bridge/server/mcp.ts
```

A client with a JSON config, such as Cursor or Claude Desktop:

```json
{ "mcpServers": { "dia-bridge": { "command": "bun", "args": ["/path/to/dia-bridge/server/mcp.ts"] } } }
```

</details>

Update, uninstall, the CLI and what to do after a Dia update: [docs/install.md](docs/install.md).

## Try it

Ask your agent:

> Use Dia. Find the 3 most upvoted feature requests on r/ObsidianMD this month. Add each one to the ideas board in my open tab, with its votes, link and a short quote.

The agent reads Reddit in tabs of its own, then fills in the form in your tab three times. You can keep using Dia.

> Use Dia. In my Second space, go through the signup flow at http://localhost:3000/signup with test data and tell me what breaks.

The agent clicks through each step and reports what it finds. At a password step it stops and marks the tab "Needs your password". dia-bridge does not let an agent type into a password field. Click the toolbar icon, then **Take over**.

The video uses a small sample app on localhost for the ideas board and the signup flow.

## How it works

```
agent ── MCP ──> daemon ── WebSocket ──> extension (tabs, pages, CDP)
                   │
                   └──── socket ───────> tweak inside Dia (rows, spaces, marks)
```

- The extension controls tabs and pages through `chrome.debugger`, so input goes to background tabs.
- A [DiaTweaks](https://github.com/JaceThings/DiaTweaks) tweak runs inside Dia. It finds tabs in every space and draws the marks on the tab.
- The daemon joins the two parts and serves the MCP tools and a CLI.

More: [how it works](docs/how-it-works.md) and [what we measured in Dia](docs/dia-internals.md).

## Status

dia-bridge is early. It is tested with Dia 1.63 on macOS. The tweak uses private parts of Dia. It checks for each part when Dia starts, so a Dia update turns off only the features that changed. `doctor` tells you which ones.

dia-bridge is not made by or affiliated with The Browser Company.

## License

[MIT](LICENSE)
