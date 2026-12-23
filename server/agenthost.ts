// Client for the AgentHost tweak that runs inside Dia (tweak/AgentHost). One request per connection.
import { HOST_SOCK } from "./paths";

let seq = 0;

export function hostCall(cmd: string, args: Record<string, unknown> = {}, timeoutMs = 8000): Promise<any> {
  return new Promise((resolve, reject) => {
    const id = ++seq;
    let buf = "";
    let done = false;
    const finish = (fn: () => void, sock?: any) => { if (done) return; done = true; clearTimeout(timer); try { sock?.end(); } catch {} fn(); };
    const timer = setTimeout(() => finish(() => reject(new Error(`AgentHost timed out on ${cmd}`))), timeoutMs);
    Bun.connect({
      unix: HOST_SOCK,
      socket: {
        open(sock) { sock.write(JSON.stringify({ id, cmd, ...args }) + "\n"); },
        data(sock, chunk) {
          buf += chunk.toString();
          const nl = buf.indexOf("\n");
          if (nl < 0) return;
          const reply = JSON.parse(buf.slice(0, nl));
          finish(() => (reply.ok ? resolve(reply.res) : reject(new Error(reply.err))), sock);
        },
        error(sock, err) { finish(() => reject(err), sock); },
        close() { finish(() => reject(new Error("AgentHost closed the connection"))); },
      },
    }).catch(err => finish(() => reject(new Error(`AgentHost is not running (${err.code ?? err.message}). Install the tweak and relaunch Dia.`))));
  });
}

export async function hostAvailable(): Promise<boolean> {
  try { await hostCall("ping", {}, 1500); return true; } catch { return false; }
}
