// Loaded before every test file: a home folder of its own, and none of the settings that lead elsewhere. Agents in a test
// session read the home's settings, which must never be those of whoever runs the tests.

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const home = mkdtempSync(join(tmpdir(), "oppi-canvas-home-"));
process.env.HOME = home;
for (const name of Object.keys(process.env)) if (/^(XDG_|OPPI_|PI_|NOTEBOOK)|_API_KEY$|_TOKEN$/.test(name) && name !== "PI_ROAM_BROWSER_TESTS") delete process.env[name];
process.once("exit", () => rmSync(home, { recursive: true, force: true }));
