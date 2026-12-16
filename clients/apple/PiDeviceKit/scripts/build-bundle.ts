#!/usr/bin/env bun
// Builds PiDeviceKit's JavaScript bundle: pi-durable, pi-ai (Anthropic and faux providers) and pi-schema at the
// versions server/package-lock.json pins, plus the device runtime in ../js, as one classic script for JavaScriptCore.
//
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts          write Sources/PiDeviceKit/Resources/pi-device.js
//                                                                  and ../bundle.lock (versions, sizes, SHA-256)
//   bun clients/apple/PiDeviceKit/scripts/build-bundle.ts --check  rebuild in memory; exit 1 when the checked-in
//                                                                  bundle or its lock differs
//
// Run `node server/scripts/ensure-installed-deps.mjs` first: the bundle comes from server/node_modules.
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const packageDir = join(dirname(fileURLToPath(import.meta.url)), "..");
const repoRoot = join(packageDir, "..", "..", "..");
const serverModules = join(repoRoot, "server", "node_modules");
const resourcesDir = join(packageDir, "Sources", "PiDeviceKit", "Resources");
const bundlePath = join(resourcesDir, "pi-device.js");
const lockPath = join(packageDir, "bundle.lock");

// Packages whose code lands in the bundle; each must match server/package-lock.json.
const pinned = [
	"@earendil-works/pi-durable",
	"@earendil-works/pi-ai",
	"@earendil-works/pi-schema",
	"@earendil-works/chord",
	"@anthropic-ai/sdk",
];

function fail(message: string): never {
	process.stderr.write(`build-bundle: ${message}\n`);
	process.exit(1);
}

if (!existsSync(join(serverModules, "@earendil-works", "pi-durable"))) {
	fail(`${serverModules} has no pi-durable; run node server/scripts/ensure-installed-deps.mjs`);
}

const lockfile = JSON.parse(readFileSync(join(repoRoot, "server", "package-lock.json"), "utf8")) as {
	packages: Record<string, { version?: string }>;
};
const versions: Record<string, string> = {};
for (const name of pinned) {
	const locked = lockfile.packages[`node_modules/${name}`]?.version;
	const installed = (JSON.parse(readFileSync(join(serverModules, name, "package.json"), "utf8")) as { version: string })
		.version;
	if (!locked) fail(`${name} is not in server/package-lock.json`);
	if (installed !== locked) fail(`${name} ${installed} is installed but the lockfile pins ${locked}`);
	versions[name] = locked;
}

const esbuild = (await import(join(serverModules, "esbuild", "lib", "main.js"))) as typeof import("esbuild");

async function build(minify: boolean): Promise<string> {
	const result = await esbuild.build({
		entryPoints: [join(packageDir, "js", "entry.ts")],
		bundle: true,
		write: false,
		format: "iife",
		platform: "neutral",
		target: "safari26",
		mainFields: ["module", "main"],
		conditions: ["import", "default"],
		nodePaths: [serverModules],
		// Node-only modules sit behind lazy imports the device never takes (OAuth login servers, Bedrock).
		external: ["node:*"],
		// pi-ai resolves OAuth flow files against import.meta.url; the device registers its own flows instead.
		define: { "import.meta.url": JSON.stringify("file:///pi-device.js") },
		legalComments: "none",
		minify,
		logLevel: "warning",
		charset: "utf8",
	});
	return result.outputFiles[0]?.text ?? fail("esbuild produced no output");
}

const raw = await build(false);
const minified = await build(true);
const sha256 = createHash("sha256").update(minified).digest("hex");
const lock = `${JSON.stringify(
	{
		sha256,
		bytes: Buffer.byteLength(minified),
		unminifiedBytes: Buffer.byteLength(raw),
		esbuild: esbuild.version,
		versions,
	},
	null,
	"\t",
)}\n`;

if (process.argv.includes("--check")) {
	const current = existsSync(bundlePath) ? readFileSync(bundlePath, "utf8") : "";
	const currentLock = existsSync(lockPath) ? readFileSync(lockPath, "utf8") : "";
	if (current !== minified || currentLock !== lock) {
		fail("the checked-in bundle is stale; run bun clients/apple/PiDeviceKit/scripts/build-bundle.ts");
	}
	process.stdout.write(`bundle up to date: sha256 ${sha256}\n`);
} else {
	writeFileSync(bundlePath, minified);
	writeFileSync(lockPath, lock);
	process.stdout.write(lock);
}
