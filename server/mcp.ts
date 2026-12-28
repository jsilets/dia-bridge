// MCP server (stdio). Each agent starts its own copy; every copy forwards to the one daemon.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import { callTool } from "./client";
import { TOOLS } from "./ops";

const server = new Server(
  { name: "dia-browser-use", version: "0.1.0" },
  {
    capabilities: { tools: {} },
    instructions:
      "dia-browser-use controls the user's Dia browser in the background. Open your own tabs with tab_open. " +
      "To use a tab the user already has, call work_on_tab first, and call finish when you are done. " +
      "Read pages with snapshot and act with click and type by ref. Never bring Dia to the front. " +
      "If a tool says the user stopped agents, stop and tell the user. When a tool returns needsUser (a password, a code, a CAPTCHA or card details), tell the user and call wait_for_user. Call handoff only for a step that needs the user and that dia-browser-use did not detect.",
  },
);

// The agent's name labels its tab group ("Claude"). DIA_BROWSER_USE_AGENT overrides the client's own name.
const agentName = () => process.env.DIA_BROWSER_USE_AGENT || server.getClientVersion()?.name || "agent";

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: TOOLS.map(t => ({ name: t.name, description: t.description, inputSchema: { type: "object", properties: t.input, required: t.required ?? [] } })),
}));

server.setRequestHandler(CallToolRequestSchema, async req => {
  try {
    const res = await callTool(req.params.name, req.params.arguments ?? {}, agentName());
    if (req.params.name === "screenshot" && res?.path) {
      const data = Buffer.from(await Bun.file(res.path).arrayBuffer()).toString("base64");
      return { content: [{ type: "image", data, mimeType: "image/png" }, { type: "text", text: res.path }] };
    }
    return { content: [{ type: "text", text: typeof res === "string" ? res : JSON.stringify(res, null, 2) }] };
  } catch (e: any) {
    return { isError: true, content: [{ type: "text", text: e?.message ?? String(e) }] };
  }
});

await server.connect(new StdioServerTransport());
