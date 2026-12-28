# Install and setup

You need:

- macOS on Apple silicon.
- [Bun](https://bun.sh).
- [Dia](https://www.diabrowser.com) in `/Applications`.
- [DiaTweaks](https://github.com/JaceThings/DiaTweaks), installed from source at a commit you reviewed. The install script does not install it for you.

Then run one command from the repo:

```sh
scripts/install
```

The script does these steps. Each step changes only what differs, so you can run it again at any time.

1. It installs the packages (`bun install`).
2. It copies the AgentHost tweak into DiaTweaks and builds it. It copies the extension to `~/Library/Application Support/dia-browser-use/extension`. AgentHost loads the extension in every Dia profile.
3. It builds the core into `~/Library/Application Support/dia-browser-use/core`.
4. It installs the daemon as the launchd job `co.dia-browser-use.daemon`, so it runs at login.
5. It adds the MCP server to Claude Code and Codex, if they are installed and do not have it yet.
6. It writes a manifest of what it installed (`install.json`), and runs `dia-browser-use doctor`.

Dia loads the tweak, the extension and the core at launch. When one of them changed, the script tells you to relaunch Dia. `scripts/install --relaunch` quits Dia and opens it again in the background. Use `--no-mcp` to skip step 5.

The scripts copy files. They do not link into the repo: a link into `~/Documents` makes Dia and launchd wait on a hidden macOS privacy prompt.

## Check the install

```sh
bun server/cli.ts doctor
```

Doctor prints one line for each check, with a fix for each failure. It checks:

- Bun, Dia, DiaTweaks, and that the AgentHost tweak is on.
- The repo against the manifest: did the code change since the install?
- The installed files against the manifest: did something else change them?
- The running parts against the installed files: the daemon build, the extension version in each profile, and the core that Dia loaded.
- The core features in this Dia version (see [Dia updates](dia-internals.md#dia-updates)).
- The MCP server in Claude Code and Codex.

## Add the MCP server to other agents

`scripts/install` adds the server to Claude Code and Codex. For another client, add it yourself:

```sh
claude mcp add --scope user dia-browser-use -- bun /path/to/dia-browser-use/server/mcp.ts
codex mcp add dia-browser-use -- bun /path/to/dia-browser-use/server/mcp.ts
gemini mcp add dia-browser-use bun /path/to/dia-browser-use/server/mcp.ts
```

A client with a JSON config (Cursor, Claude Desktop and others):

```json
{ "mcpServers": { "dia-browser-use": { "command": "bun", "args": ["/path/to/dia-browser-use/server/mcp.ts"] } } }
```

Codex in `~/.codex/config.toml`:

```toml
[mcp_servers.dia-browser-use]
command = "bun"
args = ["/path/to/dia-browser-use/server/mcp.ts"]
```

The agent's name comes from the MCP client. Set `DIA_BROWSER_USE_AGENT` to change it. Each agent gets its own group, named after the agent: "Claude", "Codex", "Gemini", "Cursor" or "GPT".

## The CLI

Each MCP tool is also a CLI command:

```sh
bun server/cli.ts tools
bun server/cli.ts tab_open --url https://example.com
bun server/cli.ts snapshot --tabId 123
bun server/cli.ts click --tabId 123 --ref e5
```

## After a Dia update

1. Run `bun server/cli.ts doctor`.
2. If DiaTweaks says Dia needs a new patch, follow its steps, then run `scripts/install --relaunch`.
3. If doctor says a core feature is off, only that feature stops working. The other tools keep working. See [Dia updates](dia-internals.md#dia-updates) for how to fix it, or open an issue with the doctor output.

## Update dia-browser-use

```sh
git pull
scripts/install --relaunch
```

The project had the name dia-bridge before. `scripts/install` moves an install with the old name to the new name. Relaunch Dia after it.

## Uninstall

```sh
scripts/uninstall --dry-run   # shows each step
scripts/uninstall
```

It stops the daemon and removes its launchd job. It removes the MCP server from Claude Code and Codex, where it points at this copy. It turns the tweak off and removes it. It moves the installed files to the Trash. Bun, Dia, DiaTweaks and the repo stay. Relaunch Dia after it.
