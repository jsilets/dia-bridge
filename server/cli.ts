#!/usr/bin/env bun
// dia-browser-use CLI. Every MCP tool is also a command:  dia-browser-use <tool> [--key value ...]
//   dia-browser-use tabs_list --query github
//   dia-browser-use snapshot --tabId 123
//   dia-browser-use type --tabId 123 --ref e4 --text "hello" --submit
// Extra commands: daemon (run it in the foreground), resume (let agents run again after you clicked OK on the debug bar), tools.
import { callTool } from "./client";
import { TOOLS } from "./ops";

const [cmd, ...rest] = process.argv.slice(2);

function parseArgs(list: string[], schema: Record<string, any>) {
  const out: Record<string, unknown> = {};
  for (let i = 0; i < list.length; i++) {
    const m = list[i].match(/^--([A-Za-z]+)(?:=(.*))?$/);
    if (!m) throw new Error(`unexpected argument ${list[i]}`);
    const key = m[1];
    const type = schema[key]?.type;
    let value: string | undefined = m[2];
    if (value === undefined && type !== "boolean") value = list[++i];
    if (type === "boolean") out[key] = value === undefined ? true : value !== "false";
    else if (type === "number") out[key] = Number(value);
    else out[key] = value;
  }
  return out;
}

function usage() {
  console.log("usage: dia-browser-use <tool> [--key value ...]\n\ntools:");
  for (const t of TOOLS) console.log(`  ${t.name.padEnd(14)} ${t.description}`);
  console.log("\n  doctor         check every part of the install, with a fix for each failure\n  daemon         run the daemon in the foreground\n  resume         let agents run again after you clicked OK on Dia's debug bar");
}

if (!cmd || cmd === "help" || cmd === "--help" || cmd === "tools") { usage(); process.exit(0); }
if (cmd === "daemon") { await import("./daemon"); }
else if (cmd === "doctor") { const { printDoctor } = await import("./doctor"); process.exit((await printDoctor()) ? 0 : 1); }
else {
  const tool = TOOLS.find(t => t.name === cmd);
  if (!tool && cmd !== "resume") { console.error(`unknown command ${cmd}`); usage(); process.exit(2); }
  try {
    const res = await callTool(cmd, tool ? parseArgs(rest, tool.input) : {}, process.env.DIA_BROWSER_USE_AGENT || "cli");
    console.log(typeof res === "string" ? res : JSON.stringify(res, null, 2));
  } catch (e: any) { console.error(e?.message ?? String(e)); process.exit(1); }
}
