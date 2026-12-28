# dia-browser-use

dia-browser-use lets AI agents work in your [Dia](https://www.diabrowser.com) browser, alongside you. It works with Claude Code, Codex and any other MCP agent. Agents fill in forms, change settings in dashboards that have no API, test a flow in your product and move data from one site to another. Several agents work at the same time, in your real tabs and in any space, while you use Dia yourself. Dia shows what each agent does.

![Dia with two agents at work. Claude fills in a store listing and an ideas board in your tabs, and reads Reddit in its own tabs. Codex changes deploy settings and tests a signup flow. The toolbar list shows that a tab in the Personal space needs your password.](https://github.com/user-attachments/assets/d6a65f86-b72d-4173-8d98-b5ca0bb7d9ea)

- **Agents work alongside you.** Several agents work at the same time, each in its own tabs. Dia never comes to the front, and the cursor never moves, so you keep working in Dia or in another app.
- **It uses your own tabs.** An agent can act on a tab you already have open. It puts the tab back when it is done.
- **It works in any space.** An agent can work in a space you are not looking at. The toolbar list groups the tabs by space, so you see the work in every space.
- **Dia shows the work.** Each agent gets a group in the sidebar. Each tab says what the agent does now, such as "Filling in What's new". A check mark shows when the agent is done.
- **You stay in control.** An agent stops at a password, a one-time code, a CAPTCHA or card details, and the tab says "Needs your password". Click **Take over** to go to the tab, also in another space, or **Stop** to end the agent's work.

## Install

You need macOS on Apple silicon, [Bun](https://bun.sh), Dia in `/Applications`, and [DiaTweaks](https://github.com/JaceThings/DiaTweaks). Install DiaTweaks from source, at a commit you reviewed.

```sh
git clone https://github.com/jsilets/dia-browser-use
cd dia-browser-use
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
claude mcp add --scope user dia-browser-use -- bun /path/to/dia-browser-use/server/mcp.ts
codex mcp add dia-browser-use -- bun /path/to/dia-browser-use/server/mcp.ts
gemini mcp add dia-browser-use bun /path/to/dia-browser-use/server/mcp.ts
```

A client with a JSON config, such as Cursor or Claude Desktop:

```json
{ "mcpServers": { "dia-browser-use": { "command": "bun", "args": ["/path/to/dia-browser-use/server/mcp.ts"] } } }
```

</details>

Update, uninstall, the CLI and what to do after a Dia update: [docs/install.md](docs/install.md).

## Try it

Ask your agent:

> Use Dia. In my open store console tab, fill in version 2.4 from CHANGELOG.md. Save it as a draft, and do not submit it.

> Use Dia. Find this month's top feature requests on r/ObsidianMD. Add each one to the ideas board in my open tab, with its link and a short quote.

> Use Dia. In the deploy dashboard, add the production variable CHECKOUT_V2=true and save.

> Use Dia. Test the signup flow on localhost:3000. If a step fails, tell me which request failed and what the console says.

> Use Dia. In my Personal space, start a return for order A-482913.

![Three close-ups. Left: agents at work in your space. Middle: a tab in the Personal space that needs your password. Right: the store listing, saved, with a check mark on its tab.](https://github.com/user-attachments/assets/98321e7e-f1be-4697-a1f0-2d86401bac83)

From left to right:

- **Work in your space.** Claude and Codex each have a group. Each tab says what the agent does.
- **Work in another space.** The agent stops at the sign-in and marks the tab "Needs your password". dia-browser-use does not let an agent type into a password field.
- **Done, in your tab.** The draft is saved, and the tab has a check mark.

The images use small sample apps on localhost: Acme Console, Acme Cloud, Acme Store and Acme Notes. Reddit and Hacker News are the real sites, read without an account.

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

dia-browser-use is early. It is tested with Dia 1.63 on macOS. The tweak uses private parts of Dia. It checks for each part when Dia starts, so a Dia update turns off only the features that changed. `doctor` tells you which ones.

dia-browser-use is not made by or affiliated with The Browser Company or the [browser-use](https://github.com/browser-use/browser-use) project.

## License

[MIT](LICENSE)
