// The install manifest and `dia-browser-use doctor`.
// scripts/install writes a manifest of what it installed: the git commit, and a sha256 for each source file
// and each installed file. Doctor compares three things, one line per check: the repo with the manifest
// (did the code change since the install?), the installed files with the manifest (did something else change
// them?), and the running parts with the installed files (does Dia or the daemon still run an old copy?).
//   bun server/doctor.ts                 run the checks (also: dia-browser-use doctor)
//   bun server/doctor.ts daemon-build    print the build id that install-launchd puts in the daemon bundle
//   bun server/doctor.ts write-manifest  write the manifest (scripts/install runs this)
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, relative } from "node:path";
import { hostCall } from "./agenthost";
import { DAEMON_SOCK, SUPPORT } from "./paths";

const REPO = join(import.meta.dir, "..");
const MANIFEST = join(SUPPORT, "install.json");
const TWEAK = join(homedir(), "Library/Application Support/DiaPatches/local/AgentHost");
const DIATWEAKS = join(homedir(), "Library/Application Support/DiaPatches/bin/diatweaks");
const LABEL = "co.dia-browser-use.daemon";

const sha = (path: string) => createHash("sha256").update(readFileSync(path)).digest("hex");
function walk(dir: string): string[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir).flatMap(n => { const p = join(dir, n); return statSync(p).isDirectory() ? walk(p) : [p]; }).sort();
}
function hashes(root: string, files: string[]) { return Object.fromEntries(files.map(f => [relative(root, f), sha(f)])); }
function run(cmd: string[], timeoutMs = 20000) {
  try {
    const r = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe", timeout: timeoutMs, env: { ...process.env, PATH: `${process.env.PATH}:/usr/bin` } });
    return { ok: r.exitCode === 0, out: r.stdout.toString() + r.stderr.toString() };
  } catch (e: any) { return { ok: false, out: String(e?.message ?? e) }; }
}
const which = (name: string) => run(["/bin/sh", "-c", `command -v ${name}`]).ok;

// The repo files that each installed part comes from.
const SOURCES = {
  daemon: () => [...walk(join(REPO, "server")).filter(f => f.endsWith(".ts")), join(REPO, "package.json"), join(REPO, "bun.lock")],
  extension: () => walk(join(REPO, "extension")),
  tweak: () => [join(REPO, "tweak/AgentHost/AgentHost.m")],
  core: () => [join(REPO, "core/Core.m")],
};
type Part = keyof typeof SOURCES;
const sourceHashes = (part: Part) => hashes(REPO, SOURCES[part]());

// The build id of the daemon bundle: a hash of its sources. The bundle reports it in the status tool.
export function daemonBuild() {
  return createHash("sha256").update(JSON.stringify(sourceHashes("daemon"))).digest("hex").slice(0, 12);
}
const newestCore = () => walk(join(SUPPORT, "core")).filter(f => /core-\d+\.dylib$/.test(f)).sort().at(-1);

function installedFiles() {
  const core = newestCore();
  return {
    ...hashes(SUPPORT, [join(SUPPORT, "daemon.js"), ...walk(join(SUPPORT, "extension")), ...(core ? [core] : [])].filter(existsSync)),
    ...Object.fromEntries(walk(TWEAK).map(f => [`DiaPatches/local/AgentHost/${relative(TWEAK, f)}`, sha(f)])),
  };
}

export function writeManifest() {
  const git = (args: string[]) => run(["git", "-C", REPO, ...args]).out.trim();
  const m = {
    commit: git(["rev-parse", "HEAD"]), dirty: git(["status", "--porcelain"]) !== "", installedAt: new Date().toISOString(), repo: REPO,
    daemonBuild: daemonBuild(), core: newestCore()?.split("/").at(-1) ?? null,
    extensionVersion: JSON.parse(readFileSync(join(REPO, "extension/manifest.json"), "utf8")).version,
    sources: Object.fromEntries((Object.keys(SOURCES) as Part[]).map(p => [p, sourceHashes(p)])),
    installed: installedFiles(),
  };
  writeFileSync(MANIFEST, JSON.stringify(m, null, 2) + "\n");
  return m;
}

// One request to the running daemon. Doctor never starts it: launchd should.
function daemonCall(tool: string, timeoutMs = 5000): Promise<any> {
  return new Promise((resolve, reject) => {
    let buf = "";
    const timer = setTimeout(() => reject(new Error("timed out")), timeoutMs);
    Bun.connect({
      unix: DAEMON_SOCK,
      socket: {
        open(s) { s.write(JSON.stringify({ id: 1, tool, args: {}, agent: "doctor" }) + "\n"); },
        data(s, chunk) {
          buf += chunk.toString();
          const nl = buf.indexOf("\n"); if (nl < 0) return;
          clearTimeout(timer); const r = JSON.parse(buf.slice(0, nl)); s.end();
          r.ok ? resolve(r.res) : reject(new Error(r.err));
        },
        error(_s, e) { clearTimeout(timer); reject(e); },
      },
    }).catch(e => { clearTimeout(timer); reject(e); });
  });
}

type Line = { ok: boolean | "warn" | "info"; what: string; detail?: string; fix?: string };

export async function doctor(): Promise<{ ok: boolean; lines: Line[] }> {
  const L: Line[] = [];
  const add = (ok: Line["ok"], what: string, detail?: string, fix?: string) => L.push({ ok, what, detail, fix });

  // Prerequisites.
  add(process.platform === "darwin" && process.arch === "arm64", "macOS on Apple silicon", `${process.platform}/${process.arch}`);
  add(true, "Bun", Bun.version);
  const plist = "/Applications/Dia.app/Contents/Info.plist";
  const dia = existsSync(plist) ? run(["/usr/bin/defaults", "read", "/Applications/Dia.app/Contents/Info", "CFBundleShortVersionString"]).out.trim() : "";
  add(!!dia, "Dia", dia || "not in /Applications", "Install Dia from https://www.diabrowser.com");
  const tweaks = existsSync(DIATWEAKS);
  add(tweaks, "DiaTweaks", tweaks ? "installed" : "missing", "Install DiaTweaks from source at a commit you reviewed: https://github.com/JaceThings/DiaTweaks");
  if (tweaks) {
    const on = /^on\s+agentHost\b/m.test(run([DIATWEAKS, "list"]).out);
    add(on, "AgentHost tweak is on", undefined, `Run: "${DIATWEAKS}" enable agentHost, then relaunch Dia`);
  }

  // Repo and installed files against the manifest.
  const m = existsSync(MANIFEST) ? JSON.parse(readFileSync(MANIFEST, "utf8")) : null;
  add(!!m, "Install manifest", m ? `commit ${String(m.commit).slice(0, 7)}${m.dirty ? " (with local changes)" : ""}, ${m.installedAt}` : "missing", "Run: scripts/install");
  if (m) {
    const stale = (Object.keys(SOURCES) as Part[]).filter(p => JSON.stringify(sourceHashes(p)) !== JSON.stringify(m.sources?.[p]));
    add(stale.length ? "warn" : true, "Installed copies match the repo", stale.length ? `changed since the install: ${stale.join(", ")}` : undefined, "Run: scripts/install");
    const now = installedFiles();
    const changed = [...new Set([...Object.keys(m.installed ?? {}), ...Object.keys(now)])].filter(k => m.installed?.[k] !== now[k]);
    add(!changed.length, "Installed files are as installed", changed.length ? `${changed.length} differ: ${changed.slice(0, 4).join(", ")}${changed.length > 4 ? ", ..." : ""}` : undefined, "Run: scripts/install");
  }

  // The daemon.
  const job = run(["/bin/launchctl", "print", `gui/${process.getuid?.()}/${LABEL}`]);
  const running = job.ok && /state = running/.test(job.out);
  add(running, "Daemon runs under launchd", job.ok ? (running ? undefined : "loaded, not running") : "not loaded", "Run: scripts/install-launchd, then see daemon.log in " + SUPPORT);
  let status = await daemonCall("status").catch((e: Error) => ({ error: e.message }));
  // The extension reconnects within a few seconds of a daemon restart (scripts/install restarts it).
  for (let i = 0; i < 16 && !status.error && !status.profiles?.length; i++) { await Bun.sleep(500); status = await daemonCall("status").catch((e: Error) => ({ error: e.message })); }
  add(!status.error, "Daemon answers", status.error, "Run: scripts/install-launchd");
  if (!status.error && m) add(status.daemonBuild === m.daemonBuild ? true : "warn", "Daemon runs the installed build",
    status.daemonBuild === m.daemonBuild ? m.daemonBuild : `runs ${status.daemonBuild ?? "an older build"}, installed ${m.daemonBuild}`, "Run: scripts/install-launchd");

  // Inside Dia: the extension, AgentHost and the core.
  if (!status.error) {
    const profiles: any[] = Array.isArray(status.profiles) ? status.profiles : [];
    const want = m?.extensionVersion;
    const old = profiles.filter(p => want && p.version !== want);
    add(profiles.length > 0, "Extension connected", `${profiles.length} profile(s)`, "Open Dia. AgentHost loads the extension in every profile. If it still fails, relaunch Dia.");
    if (profiles.length) add(old.length ? "warn" : true, "Extension version", old.length ? `${old.length} profile(s) run ${old.map(p => p.version).join(", ")}, installed ${want}` : want, "Relaunch Dia to load the installed extension");
  }
  const ping = await hostCall("ping", {}, 2000).catch((e: Error) => ({ error: e.message }));
  add(!ping.error, "AgentHost answers inside Dia", ping.error ?? `AgentHost ${ping.version}, core ${ping.coreVersion}`, "Open Dia. If it is open, relaunch it.");
  if (!ping.error && m?.core) add(ping.core === m.core ? true : "warn", "Dia runs the installed core", ping.core === m.core ? m.core : `runs ${ping.core || "none"}, installed ${m.core}`, "Relaunch Dia (scripts/install --relaunch)");
  if (!ping.error) {
    const cap = await hostCall("capabilities", {}, 5000).catch((e: Error) => ({ error: e.message }));
    const off = cap.features ? Object.entries(cap.features).filter(([k, v]) => v !== true && !k.startsWith("lab.")) : [];
    add(cap.error ? false : off.length ? "warn" : true, "Core features work in this Dia", cap.error ?? (off.length ? off.map(([, v]) => v).join("; ") : `all on, Dia ${cap.dia}`),
      "A Dia update changed a private type. See \"Dia updates\" in docs/dia-internals.md.");
  }

  // MCP registration, for each client that is installed. A client without the server is a normal setup:
  // the user may register it in another client. So it is a status line, not a warning.
  const mcp = join(REPO, "server/mcp.ts");
  for (const [client, cmd] of [["Claude Code", ["claude", "mcp", "get", "dia-browser-use"]], ["Codex", ["codex", "mcp", "get", "dia-browser-use"]]] as const) {
    if (!which(cmd[0])) continue;
    const r = run([...cmd]);
    add(r.ok ? true : "info", `${client} has the MCP server`, r.ok ? undefined : "not registered", `To use dia-browser-use in ${client}, run: scripts/install`);
    if (r.ok && !r.out.includes(mcp)) L[L.length - 1] = { ok: "warn", what: `${client} has the MCP server`, detail: "it points at another copy of dia-browser-use", fix: `Run: ${cmd[0]} mcp remove dia-browser-use, then scripts/install` };
  }
  return { ok: L.every(l => l.ok !== false), lines: L };
}

export async function printDoctor() {
  const { ok, lines } = await doctor();
  for (const l of lines) {
    console.log(`${l.ok === true ? "ok  " : l.ok === "warn" ? "warn" : l.ok === "info" ? "info" : "FAIL"}  ${l.what}${l.detail ? `: ${l.detail}` : ""}`);
    if (l.ok !== true && l.fix) console.log(`      ${l.fix}`);
  }
  return ok;
}

if (import.meta.main) {
  const cmd = process.argv[2];
  if (cmd === "daemon-build") console.log(daemonBuild());
  else if (cmd === "write-manifest") { const m = writeManifest(); console.log(`manifest: ${MANIFEST} (commit ${m.commit.slice(0, 7)})`); }
  else process.exit((await printDoctor()) ? 0 : 1);
}
