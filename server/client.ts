// Talks to the daemon over its Unix socket, and starts the daemon if it is not running.
import { existsSync } from "node:fs";
import { join } from "node:path";
import { DAEMON_SOCK } from "./paths";

let seq = 0;

function once(tool: string, args: unknown, agent: string, timeoutMs: number): Promise<any> {
  return new Promise((resolve, reject) => {
    const id = ++seq;
    let buf = "";
    let settled = false;
    const done = (fn: () => void) => { if (!settled) { settled = true; clearTimeout(timer); fn(); } };
    const timer = setTimeout(() => done(() => reject(new Error(`dia-browser-use timed out on ${tool}`))), timeoutMs);
    Bun.connect({
      unix: DAEMON_SOCK,
      socket: {
        open(s) { s.write(JSON.stringify({ id, tool, args, agent }) + "\n"); },
        data(s, chunk) {
          buf += chunk.toString();
          const nl = buf.indexOf("\n");
          if (nl < 0) return;
          const reply = JSON.parse(buf.slice(0, nl));
          done(() => (reply.ok ? resolve(reply.res) : reject(new Error(reply.err))));
          s.end();
        },
        error(_s, e) { done(() => reject(e)); },
        close() { done(() => reject(new Error("daemon closed the connection"))); },
      },
    }).catch(e => done(() => reject(e)));
  });
}

async function startDaemon() {
  const script = join(import.meta.dir, "daemon.ts");
  Bun.spawn([process.execPath, script], { stdio: ["ignore", "ignore", "ignore"], env: process.env }).unref();
  for (let i = 0; i < 50; i++) {
    await Bun.sleep(100);
    if (existsSync(DAEMON_SOCK)) { try { await once("ping", {}, "client", 1000); return; } catch {} }
  }
  throw new Error("could not start the dia-browser-use daemon");
}

export async function callTool(tool: string, args: unknown = {}, agent = "agent", timeoutMs = 120000): Promise<any> {
  try { return await once(tool, args, agent, timeoutMs); }
  catch (e: any) {
    const down = ["ENOENT", "ECONNREFUSED"].includes(e?.code) || /ENOENT|ECONNREFUSED|Failed to connect/.test(String(e?.message));
    if (!down) throw e;
    await startDaemon();
    return once(tool, args, agent, timeoutMs);
  }
}
