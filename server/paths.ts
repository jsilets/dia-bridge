import { homedir } from "node:os";
import { join } from "node:path";

export const SUPPORT = process.env.DIA_BROWSER_USE_HOME || join(homedir(), "Library/Application Support/dia-browser-use");
export const DAEMON_SOCK = join(SUPPORT, "daemon.sock");
export const HOST_SOCK = join(SUPPORT, "host.sock");
export const SHOTS = join(SUPPORT, "screenshots");
export const EXT_PORT = Number(process.env.DIA_BROWSER_USE_PORT || 8765);
