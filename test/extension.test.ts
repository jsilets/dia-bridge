import { expect, test } from "bun:test";
import { existsSync, readFileSync } from "fs";
import { join } from "path";

const dir = join(import.meta.dir, "..", "extension");
const manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8"));

// Dia keeps running the worker script it registered for a URL, even after the version changes.
// A new version must therefore ship its worker under a new file name.
test("the service worker's file name carries the extension version", () => {
  const worker = manifest.background.service_worker;
  expect(worker).toBe(`sw-${manifest.version}.js`);
  expect(existsSync(join(dir, worker))).toBe(true);
  const code = readFileSync(join(dir, worker), "utf8");
  expect(/const VERSION = '([^']+)'/.exec(code)?.[1]).toBe(manifest.version);
});
