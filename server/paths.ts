import { homedir } from "node:os";
import { join } from "node:path";

export const SUPPORT = process.env.DIA_BRIDGE_HOME || join(homedir(), "Library/Application Support/dia-bridge");
export const DAEMON_SOCK = join(SUPPORT, "daemon.sock");
export const HOST_SOCK = join(SUPPORT, "host.sock");
export const SHOTS = join(SUPPORT, "screenshots");
export const EXT_PORT = Number(process.env.DIA_BRIDGE_PORT || 8765);
